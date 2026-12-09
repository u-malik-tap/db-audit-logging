# Throwaway pilot bucket (Tasks 3-5): GOVERNANCE, 1 day. Safe to destroy.
# Provide the CA on the command line:  -var "ca_certificate_pem=$(cat ca.crt)"
environment      = "sandbox"
object_lock_mode = "GOVERNANCE"
retention_days   = 1

# hosts that should send heartbeats during the pilot (certificate CN == HOST/COMPUTERNAME)
expected_hosts = []
alert_emails   = []
