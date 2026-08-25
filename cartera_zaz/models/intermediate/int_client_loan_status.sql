{{
    config(materialized='view')
}}

{#
  Loan status derived from installment behaviour at report_date, then
  counted per client by product.

  Status is NOT read from mambu.loan_account.account_state, which is always
  the current value. It is reconstructed:

    REFINANCED         refinanced by report_date and nothing left unpaid
    LIQUIDATED         nothing left unpaid
    WRITTEN_OFF        an unpaid installment 270+ days overdue
    ACTIVE_IN_ARREARS  an unpaid installment more than 5 days overdue
    ACTIVE             everything else

  The reference version reads MAX(la.account_sub_state) for the REFINANCED
  branch; this uses was_refinanced instead so the status is as of
  report_date rather than as of today.
#}

with status_pp as (
    select * from {{ ref('int_installment_status_pp') }}
),

status_bnpl as (
    select * from {{ ref('int_installment_status_bnpl') }}
),

loan_status_pp as (
    select
        client_id,
        parent_account_key,
        case
            when logical_or(was_refinanced)
                 and countif(is_fully_paid is false) = 0
                then 'REFINANCED'
            when countif(is_fully_paid is false) = 0
                then 'LIQUIDATED'
            when countif(is_fully_paid is false
                         and due_date <= date('{{ var("report_date") }}')
                         and date_diff(date('{{ var("report_date") }}'), due_date, day) >= 270) > 0
                then 'WRITTEN_OFF'
            when countif(is_fully_paid is false
                         and due_date <= date('{{ var("report_date") }}')
                         and date_diff(date('{{ var("report_date") }}'), due_date, day) > 5) > 0
                then 'ACTIVE_IN_ARREARS'
            else 'ACTIVE'
        end as loan_status
    from status_pp
    group by client_id, parent_account_key
),

loan_status_bnpl as (
    select
        client_id,
        parent_account_key,
        case
            when countif(is_fully_paid is false) = 0
                then 'LIQUIDATED'
            when countif(is_fully_paid is false
                         and due_date <= date('{{ var("report_date") }}')
                         and date_diff(date('{{ var("report_date") }}'), due_date, day) >= 270) > 0
                then 'WRITTEN_OFF'
            when countif(is_fully_paid is false
                         and due_date <= date('{{ var("report_date") }}')
                         and date_diff(date('{{ var("report_date") }}'), due_date, day) > 5) > 0
                then 'ACTIVE_IN_ARREARS'
            else 'ACTIVE'
        end as loan_status
    from status_bnpl
    group by client_id, parent_account_key
),

all_loan_statuses as (
    select client_id, parent_account_key, loan_status, 'PP' as product
    from loan_status_pp
    union all
    select client_id, parent_account_key, loan_status, 'BNPL' as product
    from loan_status_bnpl
)

select
    client_id,
    count(distinct case when product = 'BNPL' and loan_status = 'ACTIVE'
                        then parent_account_key end) as bnpl_active_count,
    count(distinct case when product = 'PP' and loan_status = 'ACTIVE'
                        then parent_account_key end) as pp_active_count,
    count(distinct case when product = 'BNPL' and loan_status = 'ACTIVE_IN_ARREARS'
                        then parent_account_key end) as bnpl_in_arrears_count,
    count(distinct case when product = 'PP' and loan_status = 'ACTIVE_IN_ARREARS'
                        then parent_account_key end) as pp_in_arrears_count,
    count(distinct case when product = 'BNPL' and loan_status = 'LIQUIDATED'
                        then parent_account_key end) as bnpl_liquidated_count,
    count(distinct case when product = 'PP' and loan_status = 'LIQUIDATED'
                        then parent_account_key end) as pp_liquidated_count,
    count(distinct case when product = 'BNPL' and loan_status = 'REFINANCED'
                        then parent_account_key end) as bnpl_refinanced_count,
    count(distinct case when product = 'PP' and loan_status = 'REFINANCED'
                        then parent_account_key end) as pp_refinanced_count,
    count(distinct case when product = 'BNPL' and loan_status = 'WRITTEN_OFF'
                        then parent_account_key end) as bnpl_written_off_count,
    count(distinct case when product = 'PP' and loan_status = 'WRITTEN_OFF'
                        then parent_account_key end) as pp_written_off_count
from all_loan_statuses
group by client_id