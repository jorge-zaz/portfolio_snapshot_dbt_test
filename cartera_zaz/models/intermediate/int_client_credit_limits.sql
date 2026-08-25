{{
    config(materialized='view')
}}

{#
  Credit limit per client and product at report_date.

  Same rewind pattern as the due dates: gateway_public.credit_lines holds
  the CURRENT limit, so any limit change made after report_date has to be
  undone. The change history lives in mambu.activity as
  LINE_OF_CREDIT_EDITED with a field change named AMOUNT.

  NOTE ON THE REFERENCE VERSION
  The original query filters changes_credit_limits to
  `DATE(a.timestamp_) <= report_date` and then filters limite_con_cambios
  to `DATE(clc.timestamp_) >= report_date`. Those two conditions overlap
  only on report_date itself, so the rewind almost never fires — and any
  client flagged by clients_with_changes but missing from
  limite_con_cambios ends up with a NULL credit limit rather than their
  current one. This model uses `> report_date` for the rewind, which is
  what the logic appears to intend.
#}

with activity as (
    select * from {{ ref('stg_mambu_activity') }}
),

field_change_item as (
    select * from {{ ref('stg_field_change_item') }}
),

loan_base as (
    select *
    from {{ ref('stg_loan_base') }}
    where date(created_at) <= date('{{ var("report_date") }}')
),

client_ids as (
    select distinct client_id from loan_base
),

-- every credit limit change recorded after the snapshot date
changes_after_report_date as (
    select
        a.client_key,
        a.line_of_credit_key,
        a.timestamp_ as edited_at,
        cast(f.original_value_raw as float64) as limit_before,
        cast(f.new_value_raw as float64) as limit_after,
        cl.product
    from activity as a
    inner join field_change_item as f
        on a.encoded_key = f.activity_key
    left join {{ source('gateway_public', 'credit_lines') }} as cl
        on a.line_of_credit_key = cl.banking_id
    where a.type = 'LINE_OF_CREDIT_EDITED'
      and f.field_change_name = 'AMOUNT'
      and date(a.timestamp_) > date('{{ var("report_date") }}')
),

-- earliest post-snapshot change per line: its "before" value is the
-- limit as it stood at report_date
limit_at_report_date as (
    select
        client_key,
        line_of_credit_key,
        product,
        limit_before as credit_limit_at_report_date
    from changes_after_report_date
    qualify row_number() over (
        partition by client_key, line_of_credit_key order by edited_at
    ) = 1
),

latest_credit_lines as (
    select
        cl.client_id,
        cl.product,
        cl.credit_limit
    from {{ source('gateway_public', 'credit_lines') }} as cl
    qualify row_number() over (
        partition by cl.client_id, cl.product order by cl.created_at desc
    ) = 1
)

select
    cid.client_id,

    coalesce(pp_change.credit_limit_at_report_date, pp_line.credit_limit)
        as pp_credit_limit,

    coalesce(bnpl_change.credit_limit_at_report_date, bnpl_line.credit_limit)
        as bnpl_credit_limit

from client_ids as cid

left join latest_credit_lines as pp_line
    on cid.client_id = pp_line.client_id
    and pp_line.product = 'PERSONAL_LOAN'
left join latest_credit_lines as bnpl_line
    on cid.client_id = bnpl_line.client_id
    and bnpl_line.product = 'BNPL'

left join limit_at_report_date as pp_change
    on cid.client_id = pp_change.client_key
    and pp_change.product = 'PERSONAL_LOAN'
left join limit_at_report_date as bnpl_change
    on cid.client_id = bnpl_change.client_key
    and bnpl_change.product = 'BNPL'