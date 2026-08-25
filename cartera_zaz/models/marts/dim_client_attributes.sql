{{
    config(materialized='table')
}}

with loan_base as (
    -- deliberately NOT filtered by report_date: origination is the client's
    -- first loan ever, not their first loan before some snapshot
    select
        lb.banking_key,
        lb.client_id,
        lb.created_at,
        lb.product, 
        lb.longitude, 
        lb.latitude
    from {{ ref('stg_loan_base') }} as lb
),

first_bnpl_transaction as (
    select
        t.client_id,
        t.banking_encoded_key as banking_key,
        coalesce(nullif(s.name, ''), 'N/A') as client_origination_store,
        tr.store_id,
        coalesce(nullif(b.name, ''), 'N/A') as client_origination_brand,
        trim(concat(
            coalesce(sal.name, ''), ' ',
            coalesce(sal.paternal_surname, ''), ' ',
            coalesce(sal.maternal_surname, '')
        )) as client_origination_salesman,
        t.latitude  as first_transaction_latitude,
        t.longitude as first_transaction_longitude
    from {{ source('gateway_business', 'transaction') }} as t
    left join {{ source('gateway_business', 'transaction_request') }} as tr
        on t.transaction_request_id = tr.id
    left join {{ source('gateway_public', 'store') }} as s
        on tr.store_id = s.id
    left join {{ source('gateway_public', 'brand') }} as b
        on s.brand_id = b.id
    left join {{ source('gateway_business', 'salesman') }} as sal
        on tr.salesman_id = sal.id
    where t.status in ('ACTIVE', 'LIQUIDATED')
    qualify row_number() over (
        partition by t.client_id order by t.created_at
    ) = 1
),

client_summary as (
    select
        c.id as client_id,
        date(c.created_at) as client_origination_date,
        c.payment_center_id as customer_id,
        c.onboarding_id,
        substr(c.curp, 12, 2) as birth_state_code,
        coalesce(
            sc.state_name,
            concat('Desconocido (', substr(c.curp, 12, 2), ')')
        ) as birth_state,
        case substr(c.curp, 11, 1)
            when 'H' then 'Hombre'
            when 'M' then 'Mujer'
        end as gender,
        safe.date(
            case
                when safe_cast(substr(c.curp, 17, 1) as int64) is not null
                    then 1900 + safe_cast(substr(c.curp, 5, 2) as int64)
                else 2000 + safe_cast(substr(c.curp, 5, 2) as int64)
            end,
            safe_cast(substr(c.curp, 7, 2) as int64),
            safe_cast(substr(c.curp, 9, 2) as int64)
        ) as birth_date
    from {{ source('gateway_public', 'client') }} as c
    left join {{ source('vistas', 'curp_state_codes') }} as sc
        on substr(c.curp, 12, 2) = sc.state_code
),

------------------------------------------------------------------
-- origination product + state (geo lookup on the first loan)
------------------------------------------------------------------
first_loan as (
    select
        lb.client_id,
        lb.banking_key as origination_banking_key,
        case lb.product
            when 'BNPL' then 'BNPL'
            when 'PP'   then 'PERSONAL LOAN'
        end as origination_type,
        lb.latitude,
        lb.longitude
    from loan_base as lb
    qualify row_number() over (
        partition by lb.client_id order by lb.created_at asc
    ) = 1
),

origination_type as (
    select
        fl.client_id,
        fl.origination_banking_key,
        fl.origination_type,
        ent.nom_ent as transaction_state
    from first_loan as fl
    left join {{ source('gateway_public', 'geo_ent') }} as ent
        on fl.latitude is not null
        and fl.longitude is not null
        and st_contains(
            st_geogfromtext(ent.geometry),
            st_geogpoint(
                safe_cast(fl.longitude as float64),
                safe_cast(fl.latitude as float64)
            )
        )
    qualify row_number() over (
        partition by fl.client_id order by ent.nom_ent
    ) = 1
),

------------------------------------------------------------------
-- cards (latest known, not point-in-time)
------------------------------------------------------------------
client_ids as (
    select distinct client_id from loan_base
),

most_recent_card as (
    select
        cid.client_id,
        b.name as tokenized_card
    from client_ids as cid
    left join {{ source('gateway_public', 'client_card_validation') }} as cv
        on cid.client_id = cv.client_id
        and cv.status = 'APPROVED'
    left join {{ source('gateway_public', 'bank') }} as b
        on cast(cv.bank_key as int64) = cast(b.key_num as int64)
    qualify row_number() over (
        partition by cid.client_id order by cv.created_at desc
    ) = 1
),

card_details as (
    select
        cs.client_id,
        cs.customer_id,
        right(cc.card_number, 4) as last4_digits_from_customer_card
    from client_summary as cs
    left join {{ source('gateway_business', 'customer_card') }} as cc
        on cs.customer_id = cc.payment_center_id
    qualify row_number() over (
        partition by cs.client_id order by cc.created_at desc
    ) = 1
),

card_details_with_card_event as (
    select
        cd.client_id,
        coalesce(
            json_value(sce.body_event, '$.payment_method.card.card_type'),
            json_value(sce.body_event, '$.payment_method.card_type')
        ) as tokenized_card_type,
        coalesce(
            json_value(sce.body_event, '$.payment_method.card.bank_name'),
            json_value(sce.body_event, '$.payment_method.bank_name')
        ) as validated_bank_account
    from card_details as cd
    left join {{ source('gateway_logs', 'save_card_event') }} as sce
        on cd.customer_id = sce.customer_id
        and cd.last4_digits_from_customer_card = right(sce.card_number, 4)
    qualify row_number() over (
        partition by cd.client_id order by sce.updated_at desc
    ) = 1
)

select
    cs.client_id,
    cs.client_origination_date,
    cs.customer_id,
    cs.onboarding_id,

    -- demographics derived from CURP
    cs.birth_state_code,
    cs.birth_state,
    cs.gender,
    cs.birth_date,

    -- BNPL origination ('N/A' for clients with no BNPL transaction)
    coalesce(ft.client_origination_store, 'N/A')    as client_origination_store,
    coalesce(ft.client_origination_brand, 'N/A')    as client_origination_brand,
    coalesce(ft.client_origination_salesman, 'N/A') as client_origination_salesman,
    ft.store_id,
    ft.first_transaction_latitude,
    ft.first_transaction_longitude,

    -- first loan of any product
    ot.origination_type,
    ot.origination_banking_key,
    ot.transaction_state,

    -- latest known card details (as of build time, not report_date)
    mrc.tokenized_card,
    cdce.tokenized_card_type,
    cdce.validated_bank_account

from client_summary as cs
left join first_bnpl_transaction as ft
    on cs.client_id = ft.client_id
left join origination_type as ot
    on cs.client_id = ot.client_id
left join most_recent_card as mrc
    on cs.client_id = mrc.client_id
left join card_details_with_card_event as cdce
    on cs.client_id = cdce.client_id