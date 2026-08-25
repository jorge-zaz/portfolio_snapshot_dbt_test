select
    la.encoded_key,
    la.id,
    la.account_state,
    la.account_sub_state,
    la.product_type_key,
    la.account_holder_key,
    la.repayment_installments
from {{ source('mambu', 'loan_account') }} as la