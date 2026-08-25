select 
pl.banking_key,
pl.client_id, 
DATETIME(TIMESTAMP(pl.created_at), 'America/Mexico_City') as created_at,
pl.installment_amount, 
'PP' as product, 
pl.annual_interest_rate, 
CASE WHEN lcs.new_loan_banking_key IS NULL THEN FALSE ELSE TRUE END as is_consolidated, 
plr.longitude as longitude, 
plr.latitude as latitude
from {{ source('gateway_personal_loan', 'personal_loan') }} as pl 
left join {{ source('gateway_personal_loan', 'personal_loan_request') }} as plr
on pl.personal_loan_request_id = plr.id 
left join {{ source('gateway_personal_loan', 'loan_consolidation_saga') }} as lcs 

on  pl.banking_key = lcs.new_loan_banking_key 

where pl.status in ('ACTIVE', 'LIQUIDATED')
UNION ALL 
select 
t.banking_encoded_key, 
t.client_id, 
DATETIME(TIMESTAMP(t.created_at), 'America/Mexico_City') as created_at,
tr.total, 
'BNPL', 
0, 
FALSE as is_consolidated,
t.longitude, 
t.latitude
from {{ source('gateway_business', 'transaction') }} as t 
left join {{ source('gateway_business', 'transaction_request') }} as tr on t.transaction_request_id = tr.id
where t.status IN ('ACTIVE', 'LIQUIDATED')

