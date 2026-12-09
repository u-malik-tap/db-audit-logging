# PRODUCTION: COMPLIANCE mode is irreversible. Nobody (not even root) can shorten or remove the
# retention, and every object written is locked for 365 days. Create this ONLY after the sandbox
# pilot has proven the key layout and content (Task 8).
environment      = "prod"
object_lock_mode = "COMPLIANCE"
retention_days   = 365

# Fill in before applying
expected_hosts        = [] # e.g. ["LEGACY-SQL-01", "LEGACY-SQL-02", "pg-onprem-01", "mongo-onprem-01"]
alert_emails          = [] # SecOps / platform on-call
break_glass_role_arns = [] # keep tiny; empty = nobody can delete or change retention
secops_principal_arns = []
