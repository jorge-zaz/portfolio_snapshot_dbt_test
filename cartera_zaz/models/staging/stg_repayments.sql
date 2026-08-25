select 
r.encoded_key, 
r.parent_account_key,
DATE(due_date) as due_date, 
DATE(repaid_date) as repaid_date, 
r.principal_due, 
r.principal_paid, 
r.interest_due, 
r.interest_paid,
(r.principal_due+ r.interest_due + r.fees_due + r.penalty_due) as total_due, 
r.state, 
r.penalty_due, 
r.penalty_paid, 
r.fees_due, 
r.fees_paid,
ROW_NUMBER() OVER(partition by parent_account_key order by due_date) as installment_number, 
la.account_state, 
la.account_sub_state
from {{source('mambu', 'repayment')}} as r 
left join  {{source('mambu', 'branch' )}} as b 
on  r.assigned_branch_key = b.encoded_key 
left join  {{source('mambu', 'loan_account')}} as la 
on r.parent_account_key = la.encoded_key
where b.name LIKE('%ZAZ%')