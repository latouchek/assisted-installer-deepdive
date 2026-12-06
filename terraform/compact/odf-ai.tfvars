# Compact cluster with ODF and OpenShift AI (config/compact-ai.env, docs/08-compact-odf-ai.md).
# Assisted Installer minimum per node with ODF and one data disk: 4+6+2 = 12 cores, 16+19+5 = 40 GiB
# (validation has-memory-for-role). 3 nodes = 120 GiB: memory overcommit on a 128 GiB host (docs/08).
vcpu          = 12
memory_mib    = 40960
os_disk_gib   = 120
data_disk_gib = 100 # vdb: the ODF OSD (Local Storage, localblock). Usable Ceph capacity = 1 disk (3 replicas)
