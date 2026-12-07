# Second spoke (siteconfig/spoke02). Each spoke has its own terraform workspace, hence its own state:
#   terraform -chdir=lab/terraform/spoke workspace select -or-create spoke02
#   terraform -chdir=lab/terraform/spoke apply -var-file=spoke02.tfvars
# The MAC must match bootMACAddress and nodeNetwork in the ClusterInstance.
name = "spoke02-node0"
mac  = "ba:bb:cc:11:91:20"
