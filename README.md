# pve-backup-all

An interactive tool that backs up **VMs and LXC containers** on a Proxmox VE node, in the style of the Proxmox helper scripts. You paste one command into the Proxmox host shell, and menus walk you through every choice. Nothing runs until you confirm.

## Run it (one command)

Paste this into the **Proxmox host shell** as root (Datacenter → your node → Shell):

```bash
bash -c "$(curl -fsSL https://raw.githubusercontent.com/Blueline-Sec-644/proxmox-backup-all/main/pve-backup-all.sh)"
```

Want to read the script before running it? (A good habit with any script piped from the internet.)

```bash
curl -fsSL https://raw.githubusercontent.com/Blueline-Sec-644/proxmox-backup-all/main/pve-backup-all.sh -o pve-backup-all.sh
less pve-backup-all.sh
bash pve-backup-all.sh
```

## What it asks you

1. **LXC containers**: a checklist of every container with its ID, name and status, running and stopped. **Nothing is ticked**, so tick the ones you want backed up.
2. **Virtual machines**: the same checklist for every VM.
   If the node has no containers or no VMs, it tells you so and skips that question. If you tick nothing in either list, it asks whether to go back and choose.
3. **Backup mode** (default: snapshot):
   - **snapshot**: live backup, no downtime
   - **suspend**: the guest is paused for a short time
   - **stop**: shut down, back up, start again. This is the most consistent. Guests that were off stay off.
4. **Where to save**: every active Proxmox storage that accepts backups, shown with its free space, or a **custom directory** (USB, NFS mount, ...). It offers to create the directory if it doesn't exist.
5. **Compression**: zstd, gzip, lzo or none. This is skipped for Proxmox Backup Server storage, which compresses on its own.
6. **Retention** (Proxmox storage only): keep all old backups, or keep only the newest N per guest.
7. **Confirm**: a full summary, then Yes/No.

Stopped guests are backed up too, and they stay stopped.

Cancel or Esc at any step exits without backing anything up.

## How backups are labelled (name + ID + timestamp)

| Destination | Result |
|---|---|
| Proxmox storage | `vzdump-<qemu/lxc>-<ID>-<YYYY_MM_DD-HH_MM_SS>.<ext>`. The guest **name**, ID, node and mode go into the backup **Notes**, so you see them in the GUI. A CSV manifest is saved to `/var/log/pve-backup-all/`. |
| Custom directory | `<dir>/pve-backup_<timestamp>/<ID>-<name>/vzdump-...`, plus a `guest-info.txt` in each guest folder and a `manifest.csv` for the run. |

The filenames are left as standard vzdump names so restore keeps working from the GUI and from `qmrestore` / `pct restore`.

## Restore

```bash
# Virtual machine
qmrestore <your-backup-file-path> <vm-id>

# LXC container
pct restore <container-id> <your-backup-file-path>
```

Replace everything in `<...>`, including the arrows. Note the order: `qmrestore` takes the file first, `pct restore` takes the ID first.

You can also restore from the GUI: Storage → Backups → Restore.

## Notes
- Run it as root on the Proxmox host. It backs up guests on **that node** only.
- For LXC, snapshot mode needs snapshot-capable storage (ZFS, LVM-thin, Ceph). Otherwise vzdump falls back to suspend.
- If a guest fails, the script carries on with the rest and lists the failures at the end. Logs are kept in `/var/log/pve-backup-all/`.
- Requirements: Proxmox VE 7.2 or newer (for backup notes); everything else (`vzdump`, `whiptail`) ships with Proxmox.

## License

MIT, see [LICENSE](LICENSE). Use at your own risk, and test a restore before you rely on any backup.
