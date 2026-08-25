{{
    config(materialized='table')
}}

{#
  Client-level portfolio snapshot at report_date.

  One row per client that had at least one loan on or before report_date.
  Everything upstream is joined here; this model does no calculation of
  its own beyond aggregating the installment-level PP waterfall to client
  grain.

  Build with:
      dbt run --select +fct_client_portfolio --vars '{report_date: 2026-06-30}'
#}

with active_clients as (
    select distinct client_id
    from {{ ref('stg_loan_base') }}
    where date(created_at) <= date('{{ var("report_date") }}')
),

-- the PP waterfall is installment-level; collapse it to one row per client
waterfall_pp as (
    select
        client_id,
        sum(pp_amortized_interest_due)                as pp_amortized_interest_due,
        sum(pp_unamortized_interest_due)              as pp_unamortized_interest_due,
        sum(pp_consolidated_amortized_interest_due)   as pp_consolidated_amortized_interest_due,
        sum(pp_consolidated_unamortized_interest_due) as pp_consolidated_unamortized_interest_due
    from {{ ref('int_waterfall_pp') }}
    group by client_id
),

waterfall_bnpl as (
    select
        client_id,
        sum(case when due_date <= date('{{ var("report_date") }}')
                 then theoretical_fee - fees_paid_installment
                 else 0 end) as bnpl_amortized_fee_due,
        sum(case when due_date > date('{{ var("report_date") }}')
                 then theoretical_fee - fees_paid_installment
                 else 0 end) as bnpl_unamortized_fee_due
    from {{ ref('int_waterfall_bnpl') }}
    where not is_consolidated
    group by client_id
)

select
    ac.client_id,

    ---------------------------------------------------------------
    -- static attributes
    ---------------------------------------------------------------
    dim.client_origination_brand,
    dim.client_origination_store,
    dim.client_origination_salesman,
    dim.client_origination_date,
    dim.birth_state,
    dim.birth_date,
    dim.gender,
    dim.origination_type,
    dim.transaction_state,

    ---------------------------------------------------------------
    -- principal balances
    ---------------------------------------------------------------
    bal.bnpl_principal_balance,
    bal.pp_principal_balance,
    bal.pp_consolidated_principal_balance,
    bal.total_principal_balance,

    ---------------------------------------------------------------
    -- interest and fees
    ---------------------------------------------------------------
    coalesce(wb.bnpl_amortized_fee_due, 0)                    as bnpl_amortized_fee_due,
    coalesce(wb.bnpl_unamortized_fee_due, 0)                  as bnpl_unamortized_fee_due,
    coalesce(wp.pp_amortized_interest_due, 0)                 as pp_amortized_interest_due,
    coalesce(wp.pp_unamortized_interest_due, 0)               as pp_unamortized_interest_due,
    coalesce(wp.pp_consolidated_unamortized_interest_due, 0)  as pp_consolidated_unamortized_interest_due,
    coalesce(wp.pp_consolidated_amortized_interest_due, 0)    as pp_consolidated_amortized_interest_due,

    ---------------------------------------------------------------
    -- loan counts by status
    ---------------------------------------------------------------
    st.bnpl_active_count,
    st.pp_active_count,
    st.bnpl_in_arrears_count,
    st.pp_in_arrears_count,
    st.bnpl_liquidated_count,
    st.pp_liquidated_count,
    st.bnpl_refinanced_count,
    st.pp_refinanced_count,
    st.bnpl_written_off_count,
    st.pp_written_off_count,

    ---------------------------------------------------------------
    -- arrears and payment behaviour
    ---------------------------------------------------------------
    beh.is_client_in_arrears,
    beh.days_in_arrears_pp,
    beh.days_in_arrears_bnpl,
    beh.bnpl_days_difference_with_due_date,
    beh.pp_days_difference_with_due_date,
    beh.bnpl_disbursement_count_last_10_months,
    beh.pp_disbursement_count_last_10_months,

    ---------------------------------------------------------------
    -- activity in the period
    ---------------------------------------------------------------
    act.bnpl_disbursement_current_month,
    act.pp_disbursement_current_month,
    act.total_disbursement_current_month,
    act.total_due_bnpl_last_period,
    act.total_due_pp_last_period,
    act.last_transaction_date,
    act.last_payment_on_time,
    act.months_on_books,
    act.months_with_activity,

    ---------------------------------------------------------------
    -- credit limits
    ---------------------------------------------------------------
    cl.bnpl_credit_limit,
    cl.pp_credit_limit,

    ---------------------------------------------------------------
    -- cards
    ---------------------------------------------------------------
    dim.tokenized_card,
    dim.tokenized_card_type,
    dim.validated_bank_account

from active_clients as ac
left join {{ ref('dim_client_attributes') }} as dim
    on ac.client_id = dim.client_id
left join {{ ref('int_client_balances') }} as bal
    on ac.client_id = bal.client_id
left join waterfall_pp as wp
    on ac.client_id = wp.client_id
left join waterfall_bnpl as wb
    on ac.client_id = wb.client_id
left join {{ ref('int_client_loan_status') }} as st
    on ac.client_id = st.client_id
left join {{ ref('int_client_behavior') }} as beh
    on ac.client_id = beh.client_id
left join {{ ref('int_client_activity') }} as act
    on ac.client_id = act.client_id
left join {{ ref('int_client_credit_limits') }} as cl
    on ac.client_id = cl.client_id