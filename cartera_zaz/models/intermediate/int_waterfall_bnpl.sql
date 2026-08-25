with loan_base as (
    select * 
    from {{ ref('stg_loan_base') }} as lb 
    where lb.product = 'BNPL' and 
    date(lb.created_at) <= date('{{ var("report_date") }}')
), 

all_repayments as (
    select * from {{ ref('int_as_of_repayments') }}
), 

first_disbursement as (
    select parent_account_key as banking_key, creation_date
    from {{ ref('stg_loan_transactions') }}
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
    from loan_base as lb
    left join {{ ref('stg_loan_account') }} as la on lb.banking_key = la.encoded_key
    left join first_disbursement as disburse on lb.banking_key = disburse.banking_key
    left join {{ ref('stg_loan_transactions') }} as fee
        on lb.banking_key = fee.parent_account_key
        and fee.transaction_type = 'FEE'
        and fee.reversal_transaction_key is null
        and fee.creation_date = disburse.creation_date
), 

state_bnpl as (
    select
        lb.banking_key,
        sum(coalesce(lt.fees_amount, 0))      as total_paid_fees,
        sum(coalesce(lt.principal_amount, 0)) as total_principal_paid
    from loan_base as lb
    left join {{ ref('stg_loan_transactions') }} as lt
        on lb.banking_key = lt.parent_account_key
        and lt.reversal_transaction_key is null
        and lt.transaction_type = 'REPAYMENT'
        and date(lt.entry_date) <= date('{{ var("report_date") }}')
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

    from all_repayments as ar
    inner join loan_base as lb
        on ar.parent_account_key = lb.banking_key
    left join state_bnpl as sb on ar.parent_account_key = sb.banking_key
    left join theoretical_fees as tf on lb.banking_key = tf.banking_key
)
select * 
from installment_waterfall_bnpl
