# pve-backup-all

An interactive tool that backs up **VMs and LXC containers** on a Proxmox VE node, in the style of the Proxmox helper scripts. You paste one command into the Proxmox host shell, and menus walk you through every choice. Nothing runs until you confirm.

## Run it (one command)

This repo is **private**, so the command asks for a GitHub token first. The token isn't saved in your shell history. Paste this into the Proxmox host shell as root:

```bash
read -rsp "GitHub token: " GH_TOKEN; echo; bash -c "$(curl -fsSL -H "Authorization: Bearer $GH_TOKEN" -H "Accept: application/vnd.github.raw" https://api.github.com/repos/Blueline-Sec-644/proxmox-backup-all/contents/pve-backup-all.sh)"; unset GH_TOKEN
```

### Getting a token (one-time)
GitHub → Settings → Developer settings → Personal access tokens → **Fine-grained tokens** → Generate new token:
- Repository access: **Only select repositories** → `proxmox-backup-all`
- Permissions → Repository → **Contents: Read-only**
- Expiration: your choice

The token can only read this one repo.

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
qmrestore /path/vzdump-qemu-100-....vma.zst 100       # VM
pct restore 200 /path/vzdump-lxc-200-....tar.zst      # LXC
```

You can also restore from the GUI: Storage → Backups → Restore.

## Notes
- Run it as root on the Proxmox host. It backs up guests on **that node** only.
- For LXC, snapshot mode needs snapshot-capable storage (ZFS, LVM-thin, Ceph). Otherwise vzdump falls back to suspend.
- If a guest fails, the script carries on with the rest and lists the failures at the end. Logs are kept in `/var/log/pve-backup-all/`.
