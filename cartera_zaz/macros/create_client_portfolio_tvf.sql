{#
  Creates a self-contained BigQuery table function:
      `<project>.<dataset>.client_portfolio(report_date DATE)`

  Run with:
      dbt run-operation create_client_portfolio_tvf

  Every dbt model in the chain is inlined as a CTE, because the built views
  have `report_date` frozen into them at build time. Inside this function
  `report_date` is the function parameter, so callers control it.
#}

{% macro create_client_portfolio_tvf() %}

{% set sql %}

create or replace table function
  `{{ target.project }}`.`{{ target.dataset }}`.client_portfolio(report_date date)
as (

with

------------------------------------------------------------------
-- staging: loan_base (both products)
------------------------------------------------------------------
consolidated_loans as (
    select distinct lcs.new_loan_banking_key as banking_key
    from `{{ target.project }}`.`gateway_personal_loan`.`loan_consolidation_offer` as lco
    left join `{{ target.project }}`.`gateway_personal_loan`.`loan_consolidation_saga` as lcs
        on lco.id = lcs.offer_id
    where lcs.status = 'COMPLETED'
      and lcs.new_loan_id is not null
      and date(lcs.started_at) <= report_date
),

stg_loan_base as (
    select
        pl.banking_key,
        pl.client_id,
        datetime(timestamp(pl.created_at), 'America/Mexico_City') as created_at,
        pl.installment_amount,
        'PP' as product,
        pl.annual_interest_rate,
        cc.banking_key is not null as is_consolidated
    from `{{ target.project }}`.`gateway_personal_loan`.`personal_loan` as pl
    left join consolidated_loans as cc
        on pl.banking_key = cc.banking_key
    where pl.status in ('ACTIVE', 'LIQUIDATED')

    union all

    select
        t.banking_encoded_key,
        t.client_id,
        datetime(timestamp(t.created_at), 'America/Mexico_City') as created_at,
        tr.total,
        'BNPL',
        0,
        false as is_consolidated
    from `{{ target.project }}`.`gateway_business`.`transaction` as t
    left join `{{ target.project }}`.`gateway_business`.`transaction_request` as tr
        on t.transaction_request_id = tr.id
    where t.status in ('ACTIVE', 'LIQUIDATED')
),

------------------------------------------------------------------
-- staging: mambu
------------------------------------------------------------------
stg_repayments as (
    select
        r.encoded_key,
        r.parent_account_key,
        date(r.due_date) as due_date,
        date(r.repaid_date) as repaid_date,
        r.principal_due,
        r.principal_paid,
        r.interest_due,
        r.interest_paid,
        (r.principal_due + r.interest_due + r.fees_due + r.penalty_due) as total_due,
        r.state,
        r.penalty_due,
        r.penalty_paid,
        r.fees_due,
        r.fees_paid,
        row_number() over (
            partition by r.parent_account_key order by r.due_date
        ) as installment_number,
        la.account_state,
        la.account_sub_state
    from `{{ target.project }}`.`mambu`.`repayment` as r
    left join `{{ target.project }}`.`mambu`.`branch` as b
        on r.assigned_branch_key = b.encoded_key
    left join `{{ target.project }}`.`mambu`.`loan_account` as la
        on r.parent_account_key = la.encoded_key
    where b.name like 'ZAZ%'
),

stg_loan_transactions as (
    select
        lt.encoded_key as banking_key,
        lt.amount,
        lt.balance,
        lt.parent_account_key,
        lt.creation_date,
        lt.transaction_id,
        lt.entry_date,
        lt.principal_amount,
        lt.interest_amount,
        lt.fees_amount,
        lt.penalty_amount,
        lt.reversal_transaction_key,
        lt.type as transaction_type
    from `{{ target.project }}`.`mambu`.`loan_transaction` as lt
),

stg_loan_account as (
    select
        la.encoded_key,
        la.account_state,
        la.account_sub_state,
        la.product_type_key,
        la.repayment_installments
    from `{{ target.project }}`.`mambu`.`loan_account` as la
),

stg_mambu_activity as (
    select
        a.encoded_key,
        a.parent_key,
        a.loan_account_key,
        a.entity_key,
        a.entity_type,
        a.timestamp_,
        a.type,
        a.user_key
    from `{{ target.project }}`.`mambu`.`activity` as a
),

stg_field_change_item as (
    select
        f.id as field_change_item_id,
        f.field_changes_encoded_key_own as activity_key,
        f.field_changes_integer_idx as change_position,
        f.field_detail_key,
        f.field_change_name,
        f.original_value as original_value_raw,
        f.new_value as new_value_raw,
        case
            when regexp_contains(f.original_value, r'^\d{13}$')
            then timestamp_millis(cast(f.original_value as int64))
        end as original_value_ts,
        case
            when regexp_contains(f.new_value, r'^\d{13}$')
            then timestamp_millis(cast(f.new_value as int64))
        end as new_value_ts
    from `{{ target.project }}`.`mambu`.`field_change_item` as f
),

------------------------------------------------------------------
-- point-in-time repayments
------------------------------------------------------------------
refinanced_events as (
    select
        a.loan_account_key,
        min(a.timestamp_) as refinanced_at
    from stg_mambu_activity as a
    join stg_loan_account as la
        on a.loan_account_key = la.encoded_key
    where a.type = 'LOAN_ACCOUNT_SET_TO_CLOSED_REFINANCED'
      and la.account_state = 'CLOSED'
      and la.account_sub_state = 'REFINANCED'
    group by 1
),

loans_at_the_time as (
    select
        lb.*,
        r.refinanced_at,
        r.refinanced_at is not null
            and date(r.refinanced_at) <= report_date as was_refinanced
    from stg_loan_base as lb
    left join refinanced_events as r
        on lb.banking_key = r.loan_account_key
    where date(lb.created_at) <= report_date
),

schedule_events as (
    select
        a.encoded_key as activity_key,
        a.loan_account_key,
        a.timestamp_ as edited_at
    from stg_mambu_activity as a
    join loans_at_the_time as l
        on a.loan_account_key = l.banking_key
    where date(a.timestamp_) > report_date
),

entity_edits as (
    select
        encoded_key as activity_key,
        parent_key,
        entity_key as repayment_key
    from stg_mambu_activity
    where entity_type = 'REPAYMENT'
),

due_date_changes as (
    select
        c.repayment_key,
        p.loan_account_key,
        p.edited_at,
        date(f.original_value_ts) as due_date_before,
        date(f.new_value_ts) as due_date_after
    from schedule_events as p
    inner join entity_edits as c
        on c.parent_key = p.activity_key
    inner join stg_field_change_item as f
        on f.activity_key = c.activity_key
    where f.field_change_name = 'DUE_DATE'
),

rewind as (
    select
        repayment_key,
        due_date_before as due_date_as_of
    from due_date_changes
    qualify row_number() over (
        partition by repayment_key order by edited_at
    ) = 1
),

as_of_repayments as (
    select
        r.encoded_key,
        r.parent_account_key,
        l.client_id,
        l.product,
        l.is_consolidated,
        l.was_refinanced,
        l.refinanced_at,
        coalesce(rw.due_date_as_of, r.due_date) as due_date,
        r.fees_due,
        r.fees_paid,
        r.principal_due,
        r.interest_due,
        r.principal_paid,
        r.interest_paid,
        r.total_due,
        r.state,
        r.installment_number,
        rw.due_date_as_of is not null as was_rescheduled
    from stg_repayments as r
    inner join loans_at_the_time as l
        on r.parent_account_key = l.banking_key
    left join rewind as rw
        on r.encoded_key = rw.repayment_key
),

------------------------------------------------------------------
-- PP waterfall
------------------------------------------------------------------
loan_base_pp as (
    select * from loans_at_the_time where product = 'PP'
),

state_pp as (
    select
        lb.banking_key,
        sum(coalesce(lt.interest_amount, 0)) as total_paid_interest,
        sum(coalesce(lt.principal_amount, 0)) as total_principal_paid
    from loan_base_pp as lb
    left join stg_loan_transactions as lt
        on lb.banking_key = lt.parent_account_key
        and lt.reversal_transaction_key is null
        and lt.transaction_type = 'REPAYMENT'
        and date(lt.entry_date) <= report_date
    group by lb.banking_key
),

installment_waterfall_pp as (
    select
        lb.client_id,
        ar.parent_account_key,
        ar.due_date,
        ar.installment_number,
        ar.principal_due,
        ar.interest_due,
        ar.interest_paid,
        sp.total_principal_paid,
        sp.total_paid_interest,
        ar.is_consolidated,
        ar.state,
        ar.was_refinanced,
        {{ waterfall_allocation(
            component='principal',
            total_paid_column='sp.total_principal_paid',
            due_column='ar.principal_due',
            partition_by='ar.parent_account_key',
            order_by='ar.due_date'
        ) }},
        {{ waterfall_allocation(
            component='interest',
            total_paid_column='sp.total_paid_interest',
            due_column='ar.interest_due',
            partition_by='ar.parent_account_key',
            order_by='ar.due_date'
        ) }}
    from as_of_repayments as ar
    inner join loan_base_pp as lb
        on ar.parent_account_key = lb.banking_key
    left join state_pp as sp
        on ar.parent_account_key = sp.banking_key
),

waterfall_pp as (
    select
        client_id,

        sum(case
                when is_consolidated then 0
                when was_refinanced then
                    case when due_date <= report_date
                         then greatest(interest_paid - interest_paid_installment, 0)
                         else 0 end
                when due_date <= report_date
                    then interest_due - interest_paid_installment
                else 0
            end) as pp_amortized_interest_due,

        sum(case
                when is_consolidated then 0
                when was_refinanced then 0
                when due_date > report_date
                    then interest_due - interest_paid_installment
                else 0
            end) as pp_unamortized_interest_due,

        sum(case
                when not is_consolidated then 0
                when was_refinanced then
                    case when due_date <= report_date
                         then greatest(interest_paid - interest_paid_installment, 0)
                         else 0 end
                when due_date <= report_date
                    then interest_due - interest_paid_installment
                else 0
            end) as pp_consolidated_amortized_interest_due,

        sum(case
                when not is_consolidated then 0
                when was_refinanced then 0
                when due_date > report_date
                    then interest_due - interest_paid_installment
                else 0
            end) as pp_consolidated_unamortized_interest_due

    from installment_waterfall_pp
    group by client_id
),

------------------------------------------------------------------
-- BNPL waterfall
------------------------------------------------------------------
loan_base_bnpl as (
    select * from loans_at_the_time where product = 'BNPL'
),

first_disbursement as (
    select
        parent_account_key as banking_key,
        creation_date
    from stg_loan_transactions
    where transaction_type = 'DISBURSMENT'
      and reversal_transaction_key is null
    qualify row_number() over (
        partition by parent_account_key order by entry_date, transaction_id
    ) = 1
),

theoretical_fees as (
    select
        lb.banking_key,
        la.repayment_installments as number_installments,
        coalesce(safe_divide(fee.amount, la.repayment_installments), 0) as theoretical_fee
    from loan_base_bnpl as lb
    left join stg_loan_account as la
        on lb.banking_key = la.encoded_key
    left join first_disbursement as disburse
        on lb.banking_key = disburse.banking_key
    left join stg_loan_transactions as fee
        on lb.banking_key = fee.parent_account_key
        and fee.transaction_type = 'FEE'
        and fee.reversal_transaction_key is null
        and fee.creation_date = disburse.creation_date
),

state_bnpl as (
    select
        lb.banking_key,
        sum(coalesce(lt.fees_amount, 0)) as total_paid_fees,
        sum(coalesce(lt.principal_amount, 0)) as total_principal_paid
    from loan_base_bnpl as lb
    left join stg_loan_transactions as lt
        on lb.banking_key = lt.parent_account_key
        and lt.reversal_transaction_key is null
        and lt.transaction_type = 'REPAYMENT'
        and date(lt.entry_date) <= report_date
    group by lb.banking_key
),

installment_waterfall_bnpl as (
    select
        lb.client_id,
        ar.encoded_key as repayment_key,
        ar.parent_account_key,
        ar.due_date,
        ar.installment_number,
        ar.principal_due,
        ar.fees_due,
        tf.theoretical_fee,
        greatest(ar.fees_due - tf.theoretical_fee, 0) as moratorios,
        sb.total_principal_paid,
        sb.total_paid_fees,
        lb.is_consolidated,
        {{ waterfall_allocation(
            component='principal',
            total_paid_column='sb.total_principal_paid',
            due_column='ar.principal_due',
            partition_by='ar.parent_account_key',
            order_by='ar.due_date'
        ) }},
        sum(ar.fees_due) over (
            partition by ar.parent_account_key order by ar.due_date
            rows between unbounded preceding and current row
        ) as cumulative_fees_due,
        least(
            greatest(sb.total_paid_fees - coalesce(sum(ar.fees_due) over (
                partition by ar.parent_account_key order by ar.due_date
                rows between unbounded preceding and 1 preceding), 0), 0),
            greatest(ar.fees_due - tf.theoretical_fee, 0)
        ) as moratorios_paid,
        greatest(least(
            greatest(sb.total_paid_fees - coalesce(sum(ar.fees_due) over (
                partition by ar.parent_account_key order by ar.due_date
                rows between unbounded preceding and 1 preceding), 0), 0)
            - greatest(ar.fees_due - tf.theoretical_fee, 0),
            tf.theoretical_fee), 0
        ) as fees_paid_installment
    from as_of_repayments as ar
    inner join loan_base_bnpl as lb
        on ar.parent_account_key = lb.banking_key
    left join state_bnpl as sb
        on ar.parent_account_key = sb.banking_key
    left join theoretical_fees as tf
        on lb.banking_key = tf.banking_key
),

waterfall_bnpl as (
    select
        client_id,
        sum(case when due_date <= report_date
                 then theoretical_fee - fees_paid_installment
                 else 0 end) as bnpl_amortized_fee_due,
        sum(case when due_date > report_date
                 then theoretical_fee - fees_paid_installment
                 else 0 end) as bnpl_unamortized_fee_due
    from installment_waterfall_bnpl
    where not is_consolidated
    group by client_id
),

------------------------------------------------------------------
-- client spine
------------------------------------------------------------------
active_clients as (
    select distinct client_id
    from loans_at_the_time
)

select
    ac.client_id,
    coalesce(wp.pp_amortized_interest_due, 0)                as pp_amortized_interest_due,
    coalesce(wp.pp_unamortized_interest_due, 0)              as pp_unamortized_interest_due,
    coalesce(wp.pp_consolidated_amortized_interest_due, 0)   as pp_consolidated_amortized_interest_due,
    coalesce(wp.pp_consolidated_unamortized_interest_due, 0) as pp_consolidated_unamortized_interest_due,
    coalesce(wb.bnpl_amortized_fee_due, 0)                   as bnpl_amortized_fee_due,
    coalesce(wb.bnpl_unamortized_fee_due, 0)                 as bnpl_unamortized_fee_due
from active_clients as ac
left join waterfall_pp as wp on ac.client_id = wp.client_id
left join waterfall_bnpl as wb on ac.client_id = wb.client_id

);

{% endset %}

{% do run_query(sql) %}
{% do log("Table function client_portfolio created in " ~ target.dataset, info=true) %}

{% endmacro %}