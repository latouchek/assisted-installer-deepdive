# Fourth spoke (siteconfig/spoke04), on its own host 192.168.8.82 (Ryzen 9 3900X, 24 threads, 60 GiB, Ubuntu 26.04)
# with its GeForce RTX 5080 by PCI passthrough. One NIC on the LAN. Run from the spokes host, through ssh:
#   terraform -chdir=lab/terraform/spoke workspace select -or-create spoke04
#   terraform -chdir=lab/terraform/spoke apply -var-file=spoke04.tfvars
libvirt_uri = "qemu+ssh://root@192.168.8.82/system"
name        = "spoke04-node0"
# VFIO pins all the memory of the VM: 50 GiB leave ~10 GiB to the host
vcpu       = 22
memory_mib = 51200
mac        = "ba:bb:cc:11:99:20"
# Room for the images of the GPU driver, vLLM (CUDA) and OpenShift AI: the hub hit DiskPressure at 130 GiB
os_disk_gib     = 200
data_disk_gib   = 150
machine_type    = "q35"
pci_passthrough = ["0000:2b:00.0", "0000:2b:00.1"] # the GPU and its audio function: IOMMU group 16
