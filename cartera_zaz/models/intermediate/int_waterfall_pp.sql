with  loan_base as (
    select * 
    from {{ ref('stg_loan_base') }} as lb 
    where lb.product = 'PP' and 
    date(lb.created_at) <= date('{{ var("report_date") }}')

), 


all_repayments as (
    select * from {{ ref('int_as_of_repayments') }}
), 


state_pp as (
    select 
    lb.banking_key,
    sum(coalesce(lt.interest_amount,0)) as total_paid_interest, 
    sum(coalesce(lt.principal_amount,0)) as total_principal_paid, 
    from loan_base as lb 
    left join {{ ref('stg_loan_transactions') }} as lt 
    on lb.banking_key = lt.parent_account_key 
    and lt.reversal_transaction_key is null 
    and lt.transaction_type = 'REPAYMENT' 
    and date(lt.entry_date) <= date('{{ var("report_date") }}')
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
    sp.total_principal_paid, 
    sp.total_paid_interest,
    ar.is_consolidated, 
    ar.state,
    ar.was_refinanced,
    ar.principal_paid, 
    ar.interest_paid,
    {{ waterfall_allocation(
        component='principal', 
        total_paid_column = 'sp.total_principal_paid', 
        due_column = 'ar.principal_due', 
        partition_by = 'ar.parent_account_key', 
        order_by = 'ar.due_date'
    )}}, 

    {{
        waterfall_allocation(
            component='interest', 
            total_paid_column='sp.total_paid_interest', 
            due_column='ar.interest_due', 
            partition_by='ar.parent_account_key', 
            order_by='ar.due_date'
        )
    }}

    from all_repayments as ar 
    inner join loan_base as lb 
    on ar.parent_account_key = lb.banking_key 

    left join state_pp as sp 
    on ar.parent_account_key = sp.banking_key
)


select
    iwp.client_id,
    iwp.parent_account_key,
    iwp.due_date,
    iwp.installment_number,
    iwp.principal_due,
    iwp.interest_due,
    iwp.interest_paid,
    iwp.principal_paid_installment,
    iwp.interest_paid_installment,
    iwp.is_consolidated,
    iwp.was_refinanced,
    iwp.cumulative_principal_due,

    case
        when iwp.is_consolidated then 0
        when iwp.was_refinanced then
            case when iwp.due_date <= date('{{ var("report_date") }}')
                 then greatest(iwp.interest_paid - iwp.interest_paid_installment, 0)
                 else 0 end
        when iwp.due_date <= date('{{ var("report_date") }}')
            then iwp.interest_due - iwp.interest_paid_installment
        else 0
    end as pp_amortized_interest_due,

    case
        when iwp.is_consolidated then 0
        when iwp.was_refinanced then 0
        when iwp.due_date > date('{{ var("report_date") }}')
            then iwp.interest_due - iwp.interest_paid_installment
        else 0
    end as pp_unamortized_interest_due,

    case
        when not iwp.is_consolidated then 0
        when iwp.was_refinanced then
            case when iwp.due_date <= date('{{ var("report_date") }}')
                 then greatest(iwp.interest_paid - iwp.interest_paid_installment, 0)
                 else 0 end
        when iwp.due_date <= date('{{ var("report_date") }}')
            then iwp.interest_due - iwp.interest_paid_installment
        else 0
    end as pp_consolidated_amortized_interest_due,

    case
        when not iwp.is_consolidated then 0
        when iwp.was_refinanced then 0
        when iwp.due_date > date('{{ var("report_date") }}')
            then iwp.interest_due - iwp.interest_paid_installment
        else 0
    end as pp_consolidated_unamortized_interest_due

from installment_waterfall_pp as iwp