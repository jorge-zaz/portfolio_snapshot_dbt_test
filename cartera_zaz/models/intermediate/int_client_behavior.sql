{{
    config(materialized='view')
}}




{#

  Behavioural attributes per client at report_date:
    - arrears flag and days in arrears by product
    - the last 10 installments' days-past-due, as a comma string
    - disbursement counts for the last 10 calendar months, as a comma string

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

------------------------------------------------------------------
-- arrears
------------------------------------------------------------------
quality_by_client as (
    select
        client_id,
        case when countif(is_fully_paid is false
                          and due_date <= date('{{ var("report_date") }}')) > 0
             then 'YES' else 'NO'
        end as is_client_in_arrears
    from all_installments_status
    group by client_id
),

days_in_arrears_by_client as (
    select
        client_id,
        date_diff(
            date('{{ var("report_date") }}'),
            min(case when product = 'PP'
                      and is_fully_paid is false
                      and due_date <= date('{{ var("report_date") }}')
                     then due_date end),
            day
        ) as days_in_arrears_pp,
        date_diff(
            date('{{ var("report_date") }}'),
            min(case when product = 'BNPL'
                      and is_fully_paid is false
                      and due_date <= date('{{ var("report_date") }}')
                     then due_date end),
            day
        ) as days_in_arrears_bnpl
    from all_installments_status
    group by client_id
),

------------------------------------------------------------------
-- last 10 installments, days past due
------------------------------------------------------------------
last_10_pp as (
    select
        client_id,
        due_date,
        case when is_fully_paid
             then cast(date_diff(repaid_date, due_date, day) as string)
             else 'NP'
        end as days_past_due
    from status_pp
    where due_date <= date('{{ var("report_date") }}')
    qualify row_number() over (
        partition by client_id order by due_date desc
    ) <= 10
),

last_10_bnpl as (
    select
        client_id,
        due_date,
        case when is_fully_paid
             then cast(date_diff(repaid_date, due_date, day) as string)
             else 'NP'
        end as days_past_due
    from status_bnpl
    where due_date <= date('{{ var("report_date") }}')
    qualify row_number() over (
        partition by client_id order by due_date desc
    ) <= 10
),

payment_history_pp as (
    select
        client_id,
        string_agg(days_past_due, ',' order by due_date desc)
            as pp_days_difference_with_due_date
    from last_10_pp
    group by client_id
),

payment_history_bnpl as (
    select
        client_id,
        string_agg(days_past_due, ',' order by due_date desc)
            as bnpl_days_difference_with_due_date
    from last_10_bnpl
    group by client_id
),

------------------------------------------------------------------
-- disbursement counts, last 10 calendar months
------------------------------------------------------------------
last_10_calendar_months as (
    select month
    from unnest(generate_date_array(
        date_trunc(date_sub(date('{{ var("report_date") }}'), interval 9 month), month),
        date_trunc(date('{{ var("report_date") }}'), month),
        interval 1 month
    )) as month
),

all_months_transactions as (
    select
        lb.client_id,
        lb.product,
        date_trunc(date(lb.created_at), month) as month,
        count(lb.banking_key) as num_transactions
    from loan_base as lb
    group by lb.client_id, lb.product, date_trunc(date(lb.created_at), month)
),

client_ids as (
    select distinct client_id from loan_base
),

client_months as (
    select
        cid.client_id,
        m.month,
        coalesce(t_bnpl.num_transactions, 0) as num_transactions_bnpl,
        coalesce(t_pp.num_transactions, 0) as num_transactions_pp
    from client_ids as cid
    cross join last_10_calendar_months as m
    left join all_months_transactions as t_bnpl
        on cid.client_id = t_bnpl.client_id
        and m.month = t_bnpl.month
        and t_bnpl.product = 'BNPL'
    left join all_months_transactions as t_pp
        on cid.client_id = t_pp.client_id
        and m.month = t_pp.month
        and t_pp.product = 'PP'
),

transactions_10m as (
    select
        client_id,
        string_agg(cast(num_transactions_bnpl as string), ',' order by month desc)
            as bnpl_disbursement_count_last_10_months,
        string_agg(cast(num_transactions_pp as string), ',' order by month desc)
            as pp_disbursement_count_last_10_months
    from client_months
    group by client_id
)

select
    cid.client_id,
    q.is_client_in_arrears,
    d.days_in_arrears_pp,
    d.days_in_arrears_bnpl,
    php.pp_days_difference_with_due_date,
    phb.bnpl_days_difference_with_due_date,
    t10.bnpl_disbursement_count_last_10_months,
    t10.pp_disbursement_count_last_10_months
from client_ids as cid
left join quality_by_client as q         on cid.client_id = q.client_id
left join days_in_arrears_by_client as d on cid.client_id = d.client_id
left join payment_history_pp as php      on cid.client_id = php.client_id
left join payment_history_bnpl as phb    on cid.client_id = phb.client_id
left join transactions_10m as t10        on cid.client_id = t10.client_id