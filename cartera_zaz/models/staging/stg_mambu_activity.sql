select 
a.encoded_key, 
a.transaction_id, 
a.branch_key, 
a.centre_key, 
a.client_key, 
a.line_of_credit_key, 
a.loan_account_key,
a.loan_product_key, 
a.entity_key,
a.entity_type, 
a.timestamp_, 
a.type, 
a.user_key, 
a.parent_key, 
a.activity_changes_integer_idx, 
a.field_change_name
from {{ source('mambu', 'activity') }} as a