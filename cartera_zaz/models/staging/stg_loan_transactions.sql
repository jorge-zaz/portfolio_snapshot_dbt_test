select 
lt.encoded_key as banking_key, 
lt.amount, 
lt.balance, 
lt.parent_account_key, 
lt.creation_date, 
lt.transaction_id, 
lt.entry_date, 
lt.principal_amount, 
lt.interest_amount, 
lt.funders_interest_amount, 
lt.organization_commission_amount,
lt.fees_amount, 
lt.penalty_amount, 
lt.reversal_transaction_key, 
lt.type as transaction_type, 
lt.principal_balance

from {{source('mambu', 'loan_transaction')}} as lt