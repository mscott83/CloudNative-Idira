# Scripts for cloud-init and cloud-config

## Proxmox Config

Follow these steps to build a base image with SIA trust included.

1. Get the cloud image you want to use for your build. For example, the latest Ubuntu release (26.04) can be obtained thusly:
```
wget https://cloud-images.ubuntu.com/resolute/current/resolute-server-cloudimg-amd64.img
```
2. Create a VM in Proxmox. The number after "qm create" is the VM ID, this must be unique - make sure to pick a high number to avoid conflicting with any currently running machines. Add more memory and cores if you feel the need:
```
qm create 8001 --name ubuntu-cloud-26.04-image --memory 4096 --agent 1 --bios ovmf --efidisk local-lvm:0,pre-enrolled-keys=0 --socket 1 --vga serial0 --serial0 socket --net0 virtio,bridge=vmbr0,tag=10
```
3. Import the disk image to the VM. If you used a different image, amend the filename. The last value is the name of the storage location on your hypervisor:
```
qm disk import 8001 resolute-server-cloudimg-amd64.img local-lvm
```
This command will echo out the name of the disk as created, something like "vm-8001-disk-1" you will need this for the next step.
4. Add the newly created disk to the VM:
```
qm set 8001 --scsihw virtio-scsi-pci --virtio0 local-lvm:vm-8001-disk-1
```
5. Add a cloud-init drive to the VM:
```
qm set 8001 --scsi0 local-lvm:cloudinit
```
6. Set the boot order so that the cloud-image drive boots first
```
qm set 8001 --boot order=virtio0
```
7. In the Proxmox UI, set a cloud-init username and password. We will use these to log on to the VM image temporarily in order to make any config changes we want to have baked in to the image.
8. Start VM 8001. In my case I wanted to disable the systemd-networkd-wait-online service as it slowed down the build process considerably. To do this:
```
sudo mkdir -p /etc/systemd/system/systemd-networkd-wait-online.service.d
sudo tee /etc/systemd/system/systemd-networkd-wait-online.service.d/override.conf << 'EOF'
[Service]
ExecStart=
ExecStart=/bin/true
EOF

sudo systemctl daemon-reload
```
9. Having completed config of the image, we then need to "clean" the image so it's ready for cloud-init:
```
# Optional - unsets the password for the "idira" account on the machine
sudo passwd -d idira

sudo cloud-init clean
```
10. 