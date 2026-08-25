{{
    config(materialized='view')
}}

{#
  Principal balance per client at report_date, split by product and
  consolidation flag.

  The balance is not derived from the schedule: it is read off the running
  `principal_balance` that Mambu carries on each transaction, taking the
  latest transaction at or before report_date. WRITE_OFF is the exception —
  there the written-off amount is the balance.
#}

with loan_base as (
    select *
    from {{ ref('stg_loan_base') }}
    where date(created_at) <= date('{{ var("report_date") }}')
),

principal_balance as (
    select
        lt.parent_account_key as banking_key,
        case when lt.transaction_type = 'WRITE_OFF'
             then lt.principal_amount
             else lt.principal_balance
        end as principal_balance
    from {{ ref('stg_loan_transactions') }} as lt
    where lt.reversal_transaction_key is null
      and lt.transaction_type in (
          'REPAYMENT', 'DISBURSMENT', 'REPAYMENT_ADJUSTMENT',
          'WRITE_OFF', 'DISBURSMENT_ADJUSTMENT', 'WRITE_OFF_ADJUSTMENT',
          'TRANSFER', 'TRANSFER_ADJUSTMENT')
      and date(lt.entry_date) <= date('{{ var("report_date") }}')
    qualify row_number() over (
        partition by lt.parent_account_key order by lt.transaction_id desc
    ) = 1
)

select
    lb.client_id,

    sum(case when lb.product = 'BNPL' and not lb.is_consolidated
             then coalesce(pb.principal_balance, 0) else 0 end)
        as bnpl_principal_balance,

    sum(case when lb.product = 'PP' and not lb.is_consolidated
             then coalesce(pb.principal_balance, 0) else 0 end)
        as pp_principal_balance,

    sum(case when lb.product = 'PP' and lb.is_consolidated
             then coalesce(pb.principal_balance, 0) else 0 end)
        as pp_consolidated_principal_balance,

    sum(coalesce(pb.principal_balance, 0)) as total_principal_balance

from loan_base as lb
left join principal_balance as pb
    on lb.banking_key = pb.banking_key
group by lb.client_id