{{
    config(materialized='view')
}}

with active_clients as (
    select distinct client_id
    from {{ ref('stg_loan_base') }}
    where date(created_at) <= date('{{ var("report_date") }}')

),



waterfall_pp as (
    select 
    client_id,
    count(distinct parent_account_key) as pp_loan_count,
    sum(pp_amortized_interest_due)                     as pp_amortized_interest_due,
    sum(pp_unamortized_interest_due)                   as pp_unamortized_interest_due,
    sum(pp_consolidated_amortized_interest_due)        as pp_consolidated_amortized_interest_due,
    sum(pp_consolidated_unamortized_interest_due)      as pp_consolidated_unamortized_interest_due,
    sum(principal_due)                                 as pp_principal_due,
    sum(principal_paid_installment)                    as pp_principal_paid,
    sum(interest_paid_installment)                     as pp_interest_paid
    from {{ ref('int_waterfall_pp') }}
    group by client_id
), 
waterfall_bnpl as (
    select
    iwb.client_id,
    sum(case when iwb.due_date <= date('{{ var("report_date") }}')
             then iwb.theoretical_fee - iwb.fees_paid_installment
             else 0 end) as bnpl_amortized_fee_due,
    sum(case when iwb.due_date > date('{{ var("report_date") }}')
             then iwb.theoretical_fee - iwb.fees_paid_installment
             else 0 end) as bnpl_unamortized_fee_due
from {{ ref('int_waterfall_bnpl')}} as iwb
where not iwb.is_consolidated
group by iwb.client_id
)

select
    ac.client_id,
    coalesce(wp.pp_amortized_interest_due, 0)                 as pp_amortized_interest_due,
    coalesce(wp.pp_unamortized_interest_due, 0)               as pp_unamortized_interest_due,
    coalesce(wp.pp_consolidated_amortized_interest_due, 0)    as pp_consolidated_amortized_interest_due,
    coalesce(wp.pp_consolidated_unamortized_interest_due, 0)  as pp_consolidated_unamortized_interest_due,
    coalesce(wb.bnpl_amortized_fee_due, 0)                    as bnpl_amortized_fee_due,
    coalesce(wb.bnpl_unamortized_fee_due, 0)                  as bnpl_unamortized_fee_due
from active_clients as ac
left join waterfall_pp as wp on ac.client_id = wp.client_id
left join waterfall_bnpl as wb on ac.client_id = wb.client_id



