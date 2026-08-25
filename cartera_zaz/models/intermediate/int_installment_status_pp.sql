{{
    config(materialized='view')
}}

{#
  Per-installment status as of report_date.

  repaid_date is derived, not read: an installment counts as settled on the
  first payment date at which cumulative principal paid covers cumulative
  principal due through that installment. That keeps it point-in-time —
  mambu.repayment.repaid_date is always the current value.
#}

with loan_base as (
    select *
    from {{ ref('stg_loan_base') }}
    where product = 'PP'
      and date(created_at) <= date('{{ var("report_date") }}')
),

waterfall as (
    select * from {{ ref('int_waterfall_pp') }}
),

principal_payments as (
    select
        lt.parent_account_key as banking_key,
        date(lt.entry_date) as entry_date,
        lt.transaction_id,
        lt.principal_amount,
        sum(lt.principal_amount) over (
            partition by lt.parent_account_key
            order by lt.entry_date, lt.transaction_id
            rows between unbounded preceding and current row
        ) as cumulative_principal_paid
    from {{ ref('stg_loan_transactions') }} as lt
    inner join loan_base as lb
        on lt.parent_account_key = lb.banking_key
    where lt.reversal_transaction_key is null
      and lt.transaction_type = 'REPAYMENT'
      and date(lt.entry_date) <= date('{{ var("report_date") }}')
),

installment_repaid_date as (
    select
        iw.parent_account_key,
        iw.installment_number,
        min(pp.entry_date) as repaid_date
    from waterfall as iw
    left join principal_payments as pp
        on iw.parent_account_key = pp.banking_key
        and pp.cumulative_principal_paid >= iw.cumulative_principal_due
    group by
        iw.parent_account_key,
        iw.installment_number
)

select
    iw.client_id,
    iw.parent_account_key,
    iw.due_date,
    iw.installment_number,
    iw.principal_due,
    iw.principal_paid_installment,
    iw.interest_due,
    iw.interest_paid,
    iw.interest_paid_installment,
    iw.cumulative_principal_due,
    rd.repaid_date,
    iw.principal_paid_installment >= iw.principal_due as is_fully_paid,
    iw.is_consolidated,
    iw.was_refinanced,
    'PP' as product,

    -- carried through so downstream models don't recompute them
    iw.pp_amortized_interest_due,
    iw.pp_unamortized_interest_due,
    iw.pp_consolidated_amortized_interest_due,
    iw.pp_consolidated_unamortized_interest_due

from waterfall as iw
left join installment_repaid_date as rd
    on iw.parent_account_key = rd.parent_account_key
    and iw.installment_number = rd.installment_number