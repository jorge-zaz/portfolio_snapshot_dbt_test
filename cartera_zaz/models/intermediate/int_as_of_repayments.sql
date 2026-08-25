with 


activity as (
    select * from {{ ref('stg_mambu_activity') }}
), 

field_change_item as (

    select * from {{ ref('stg_field_change_item') }}
),




refinanced_events as (
    select a.loan_account_key, min(a.timestamp_) as refinanced_at
    from activity as a
    join {{ ref('stg_loan_account') }} la
        on a.loan_account_key = la.encoded_key
    where a.type = 'LOAN_ACCOUNT_SET_TO_CLOSED_REFINANCED'
      and la.account_state = 'CLOSED'
      and la.account_sub_state = 'REFINANCED'
    group by 1
), 

loans_at_the_time as (
    select lb.*, 
    r.refinanced_at, 
    r.refinanced_at is not null 
    and date(r.refinanced_at) <= date('{{ var("report_date") }}') as was_refinanced

    from {{ ref('stg_loan_base')}} as lb 
    left join refinanced_events as r
    on lb.banking_key = r.loan_account_key
    where date(lb.created_at) <= date('{{ var("report_date") }}')
),




schedule_events as (
    select
        a.encoded_key as activity_key,
        a.loan_account_key,
        a.timestamp_ as edited_at
    from activity as a
    join loans_at_the_time as l
        on a.loan_account_key = l.banking_key
    where date(a.timestamp_) > date('{{ var("report_date") }}')
),

entity_edits as (
    select 
    encoded_key as activity_key, 
    parent_key, 
    entity_key as repayment_key, 
    from activity 
    where entity_type = 'REPAYMENT'
), 
due_date_changes as (
    select 
    c.repayment_key, 
    p.loan_account_key, 
    p.edited_at, 
    date(f.original_value_ts) as due_date_before,
    date(f.new_value_ts)      as due_date_after


    from schedule_events as p 
    inner join entity_edits as c 
    on c.parent_key = p.activity_key

    inner join field_change_item as f 
    on f.activity_key = c.activity_key 
    where f.field_change_name = 'DUE_DATE'
), 

rewind as (
    select 
    repayment_key, 
    due_date_before as due_date_as_of 
    from due_date_changes
    qualify row_number() over(
        partition by repayment_key order by edited_at
    ) = 1 
), 
repayments as ( 
    select * 
    from {{ ref('stg_repayments') }}

)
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
    r.principal_paid,
    r.interest_due,
    r.interest_paid,
    r.total_due,
    r.state,
    r.installment_number,
    rw.due_date_as_of is not null as was_rescheduled
from repayments as r
inner join loans_at_the_time as l
    on r.parent_account_key = l.banking_key
left join rewind as rw
    on r.encoded_key = rw.repayment_key