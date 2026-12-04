# DataCore SANsymphony Storage Plugin for Proxmox VE

A Proxmox VE storage plugin that lets Proxmox VE use shared **iSCSI** or **NVMe/TCP** storage managed by [DataCore SANsymphony™](https://www.datacore.com/products/sansymphony/). It ships with **`ssy-plugin`**, a full-screen terminal console for managing storage, VMs, snapshots and Continuous Data Protection (CDP).

📖 **Full documentation:** [SANsymphony Storage Plugin for Proxmox](https://docs.datacore.com/SANsymphony-Storage-Plugin-for-Proxmox-WebHelp/Proxmox-Plugin/WebHelp/Overview.htm)
🔧 **Host setup:** [Proxmox Host Configuration Guide](https://docs.datacore.com/SSV-WebHelp/SSV-WebHelp/FAQ/Host-Configuration-Guide/Proxmox_Configuration_Guide.htm)

## ✨ Features

- **Shared storage across the cluster**: live migration, HA failover and Proxmox-native snapshot, rollback and full clone.
- **iSCSI or NVMe/TCP** with multipath.
- **`ssy-plugin` console**: add or remove storage, LVM-on-SSY and Directory storage, manage vDisks, pools and orphan vDisks, and view alerts.
- **Continuous Data Protection**: recover a VM to any point in its retention window.
- **SAN snapshots**, and cloning from a snapshot or recovery point.
- **Thin-provisioned LVM** on SANsymphony virtual disks, and **dynamic Raw Device Mapping (RDM)**.
- **Offline install**: the package bundles its Python libraries, so it suits air-gapped nodes.

## ✅ Compatibility

| Component | Supported |
| --- | --- |
| Proxmox VE | 8.x, 9.2.x, 9.3.1 |
| SANsymphony | 10.0 PSP22 Update 1 or later for CDP retention targets, CDP history-log resize and NVMe/TCP storage profile changes. Other features also work on older releases. |
| Transport | iSCSI, NVMe/TCP |

> [!NOTE]
> On Proxmox VE newer than 9.3.1 you may see *"SANsymphonyPlugin is implementing an older storage API; an upgrade is recommended"*. This warning is informational only.

## ⚠️ Prerequisites

Run as root on **every** node:

```bash
apt update && apt install jq
# iSCSI
apt install open-iscsi multipath-tools && systemctl enable --now multipathd
# NVMe/TCP
apt install nvme-cli && modprobe nvme-tcp
```

You also need:
- A **Virtual Disk Template** that matches the protocol: NVMe-enabled for NVMe/TCP, non-NVMe for iSCSI. To use Proxmox VE snapshots, set a preferred snapshot pool on the template.
- Network access from every node to the SANsymphony management IPs and to **every** front-end portal of the storage class. Point-to-point designs are not supported.
- A SANsymphony account that can create, modify, serve and delete virtual disks.

## 📦 Installation

Install the plugin on **every** node in the cluster.

**APT repository (recommended)**
```bash
wget -P /usr/share/keyrings https://github.com/DataCoreSoftware/Scripts/releases/download/SSY_PVE_Plugin/ssy-pgp-key.public
echo "deb [signed-by=/usr/share/keyrings/ssy-pgp-key.public] https://datacoresoftware.github.io/Scripts/ssy-apt-repo stable main" | tee /etc/apt/sources.list.d/ssy.list
apt update && apt install ssy-plugin
```

**Debian package (offline)**
```bash
wget https://github.com/DataCoreSoftware/Scripts/releases/download/SSY_PVE_Plugin/SANsymphony-plugin_2.0.0_amd64.deb
dpkg -i SANsymphony-plugin_2.0.0_amd64.deb
```

Check the install with `ssy-plugin --version`.

When it installs, the plugin applies the DataCore-recommended host settings:
- per-target iSCSI settings
- `/etc/multipath.conf`, after backing up the original to `/var/backups/SANsymphony-Plugin-Backup/`
- the udev rule `99-datacore.rules`

It then reloads the Proxmox VE services. See [Installing the plugin](https://docs.datacore.com/SANsymphony-Storage-Plugin-for-Proxmox-WebHelp/Proxmox-Plugin/WebHelp/Installing_SANsymphony_Storage_Plugin_for_Proxmox.htm) for the full list.

## ⚙️ Configuration

Add the storage once, from any one node. You can use the console:

```bash
ssy-plugin          # then choose "Add SSY storage"
```

Or use `pvesm`:

```bash
pvesm add ssy <storage-id> \
    --SSYipAddress <mgmt IPs> --SSYusername <user> --SSYpassword <password> \
    --portals <FE portal IPs> --targets <IQNs | NQN> \
    --vdTemplateName <template> --protocol iscsi|nvme-tcp \
    --nodes <pve nodes> --shared 1
```

- `protocol` defaults to `iscsi`.
- For iSCSI, give one target per portal.
- For NVMe/TCP, give a single NQN.

See [Adding a SANsymphony Storage Class](https://docs.datacore.com/SANsymphony-Storage-Plugin-for-Proxmox-WebHelp/Proxmox-Plugin/WebHelp/Adding_SANsymphony_Storage_Class_to_Proxmox.htm) for every parameter.

## 🧹 Uninstalling

Remove every `ssy:` storage first. Removing the package is blocked while any `ssy:` storage is still configured.

```bash
pvesm remove <storage-id>
apt remove ssy-plugin      # apt purge also restores the original /etc/multipath.conf
```

## 🛠 Troubleshooting

- **Verbose logging** (applies to every node in the cluster): `pvesm set <storage-id> --ssy_debug 1`. Turn it off with `--ssy_debug 0`.
- **Read the logs**:
  ```bash
  journalctl -u pvedaemon -u pvestatd -u pvescheduler --since "10 min ago" | grep SANsymphonyPlugin
  ```
- **Support bundle**: `python3 -m ssy_plugin.support` collects the logs, task history and multipath, iSCSI and NVMe state into one tarball.
- **Path state**: use `multipath -ll` for iSCSI, or `nvme list-subsys` for NVMe/TCP.

See [Troubleshooting](https://docs.datacore.com/SANsymphony-Storage-Plugin-for-Proxmox-WebHelp/Proxmox-Plugin/WebHelp/Troubleshooting.htm), [Known Issues](https://docs.datacore.com/SANsymphony-Storage-Plugin-for-Proxmox-WebHelp/Proxmox-Plugin/WebHelp/Known_Issues.htm) and [Limitations](https://docs.datacore.com/SANsymphony-Storage-Plugin-for-Proxmox-WebHelp/Proxmox-Plugin/WebHelp/Limitations.htm) for more.
