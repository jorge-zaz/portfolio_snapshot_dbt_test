{{
    config(materialized='view')
}}

{#
  Per-client activity measures at report_date:
    - disbursement amounts in the report month
    - date of the most recent loan
    - amount due in the current collection period (fortnight for PP,
      trailing 15 days for BNPL)
    - whether the most recent due installment was paid on time
    - months on books and months with activity
#}

with loan_base as (
    select *
    from {{ ref('stg_loan_base') }}
    where date(created_at) <= date('{{ var("report_date") }}')
),

status_pp as (
    select * from {{ ref('int_installment_status_pp') }}
),

status_bnpl as (
    select * from {{ ref('int_installment_status_bnpl') }}
),

all_installments_status as (
    select client_id, parent_account_key, is_fully_paid, due_date, repaid_date, product
    from status_pp
    union all
    select client_id, parent_account_key, is_fully_paid, due_date, repaid_date, product
    from status_bnpl
),

client_ids as (
    select distinct client_id from loan_base
),

------------------------------------------------------------------
-- disbursement in the report month
------------------------------------------------------------------
disbursement_by_client as (
    select
        lb.client_id,
        sum(case when lb.product = 'BNPL'
                  and date_trunc(date(lb.created_at), month)
                      = date_trunc(date('{{ var("report_date") }}'), month)
                 then lb.installment_amount else 0 end)
            as bnpl_disbursement_current_month,
        sum(case when lb.product = 'PP'
                  and date_trunc(date(lb.created_at), month)
                      = date_trunc(date('{{ var("report_date") }}'), month)
                 then lb.installment_amount else 0 end)
            as pp_disbursement_current_month,
        sum(case when date_trunc(date(lb.created_at), month)
                      = date_trunc(date('{{ var("report_date") }}'), month)
                 then lb.installment_amount else 0 end)
            as total_disbursement_current_month
    from loan_base as lb
    group by lb.client_id
),

------------------------------------------------------------------
-- most recent loan
------------------------------------------------------------------
last_transaction as (
    select
        lb.client_id,
        lb.banking_key as last_transaction_banking_key,
        lb.product as last_transaction_product,
        date(lb.created_at) as last_transaction_date
    from loan_base as lb
    qualify row_number() over (
        partition by lb.client_id order by lb.created_at desc
    ) = 1
),

------------------------------------------------------------------
-- amount due in the current collection period
------------------------------------------------------------------
total_due_bnpl as (
    select
        client_id,
        sum(principal_due + fees_due) as total_due_bnpl_last_period
    from status_bnpl
    where due_date between date_sub(date('{{ var("report_date") }}'), interval 15 day)
                       and date('{{ var("report_date") }}')
    group by client_id
),

total_due_pp as (
    select
        client_id,
        sum(principal_due + interest_due) as total_due_pp_last_period
    from status_pp
    where (
        (extract(day from date('{{ var("report_date") }}')) between 7 and 22
         and extract(day from due_date) between 7 and 22
         and date_trunc(due_date, month)
             = date_trunc(date('{{ var("report_date") }}'), month))
        or
        (extract(day from date('{{ var("report_date") }}')) < 7
         and extract(day from due_date) >= 22
         and date_trunc(due_date, month)
             = date_trunc(date_sub(date('{{ var("report_date") }}'), interval 1 month), month))
        or
        (extract(day from date('{{ var("report_date") }}')) >= 22
         and extract(day from due_date) >= 22
         and date_trunc(due_date, month)
             = date_trunc(date('{{ var("report_date") }}'), month))
    )
    group by client_id
),

------------------------------------------------------------------
-- was the latest due installment paid on time
------------------------------------------------------------------
last_due_date_by_client as (
    select
        client_id,
        max(due_date) as last_due_date
    from all_installments_status
    where due_date <= date('{{ var("report_date") }}')
    group by client_id
),

payment_status_by_client as (
    select
        ais.client_id,
        case
            when countif(ais.is_fully_paid is true) = 0
                then 'NO_HISTORY'
            when countif(ais.is_fully_paid is false
                         and ais.due_date <= date('{{ var("report_date") }}')) = 0
                 and countif(ais.due_date = ld.last_due_date
                             and date_diff(ais.repaid_date, ais.due_date, day) > 0) = 0
                then 'YES'
            else 'NO'
        end as last_payment_on_time
    from all_installments_status as ais
    left join last_due_date_by_client as ld
        on ais.client_id = ld.client_id
    group by ais.client_id
),

------------------------------------------------------------------
-- months on books / with activity
------------------------------------------------------------------
last_repayment_per_loan as (
    select
        parent_account_key,
        max(repaid_date) as last_repaid_date
    from all_installments_status
    where repaid_date is not null
    group by parent_account_key
),

loan_active_months as (
    select
        lb.client_id,
        month_active
    from loan_base as lb
    inner join last_repayment_per_loan as lrpl
        on lb.banking_key = lrpl.parent_account_key,
    unnest(generate_date_array(
        date_trunc(date(lb.created_at), month),
        date_trunc(lrpl.last_repaid_date, month),
        interval 1 month
    )) as month_active
),

months_activity as (
    select
        client_id,
        count(distinct month_active) as months_activity
    from loan_active_months
    group by client_id
),

months_by_client as (
    select
        lb.client_id,
        date_diff(
            date_trunc(date('{{ var("report_date") }}'), month),
            date_trunc(date(min(lb.created_at)), month),
            month
        ) + 1 as months_on_books,
        least(
            coalesce(ma.months_activity, 0),
            date_diff(
                date_trunc(date('{{ var("report_date") }}'), month),
                date_trunc(date(min(lb.created_at)), month),
                month
            ) + 1
        ) as months_with_activity
    from loan_base as lb
    left join months_activity as ma
        on lb.client_id = ma.client_id
    group by lb.client_id, ma.months_activity
)

select
    cid.client_id,
    d.bnpl_disbursement_current_month,
    d.pp_disbursement_current_month,
    d.total_disbursement_current_month,
    lt.last_transaction_date,
    lt.last_transaction_product,
    tdb.total_due_bnpl_last_period,
    tdp.total_due_pp_last_period,
    ps.last_payment_on_time,
    mc.months_on_books,
    mc.months_with_activity
from client_ids as cid
left join disbursement_by_client as d    on cid.client_id = d.client_id
left join last_transaction as lt         on cid.client_id = lt.client_id
left join total_due_bnpl as tdb          on cid.client_id = tdb.client_id
left join total_due_pp as tdp            on cid.client_id = tdp.client_id
left join payment_status_by_client as ps on cid.client_id = ps.client_id
left join months_by_client as mc         on cid.client_id = mc.client_id