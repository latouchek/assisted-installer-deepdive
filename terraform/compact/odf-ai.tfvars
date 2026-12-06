# Compact cluster with ODF and OpenShift AI (config/compact-ai.env, docs/08-compact-odf-ai.md).
# Assisted Installer minimum per node with ODF (master-only cluster): 10 cores, 35 GiB (35840 MiB).
vcpu          = 12
memory_mib    = 36864
os_disk_gib   = 120
data_disk_gib = 100 # vdb: the ODF OSD (Local Storage, localblock). Usable Ceph capacity = 1 disk (3 replicas)
