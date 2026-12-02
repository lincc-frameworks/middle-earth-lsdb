# Deploying the LSDB websites to a DiRAC VM

Target: stock Rocky 10 VM on UW DiRAC infrastructure.

One container serves two sites: **data.lsdb.io** (the catalog browser and the
HATS catalogs under `/hats/`) and **lsdb.io** (the project's landing page).
The VM provides a reverse proxy that handles TLS termination and routes
traffic for both names to the container on port 8080.

```bash
git clone <this repo> /root/middle-earth-lsdb
cd /root/middle-earth-lsdb
sudo ./init.sh
podman compose up -d --build
```

Then verify:

```bash
curl -s http://localhost:8080/VERSION
# the commit of data.lsdb.io that is deployed

curl -s -H 'Host: lsdb.io' http://localhost:8080/VERSION
# the commit of lsdb.io that is deployed; a different value
# from the line above shows Apache is telling the two sites apart

curl -s http://localhost:8080/ | grep -o '<title>.*</title>'
# <title>LSDB</title>

curl -s -o /dev/null -w '%{http_code}\n' http://localhost:8080/hats/
# 200 (a directory listing of the published catalogs)

curl -s http://localhost:9110/metrics | grep -E 'load1 |filesystem_size|source_success'
# service_vm_load1 ..., one filesystem_size line per local disk filesystem,
# and service_vm_monitor_source_success{source="..."} 1 for all five sources
```

Then register the VM with the gadget monitor; see "Monitoring" below.

## What each piece does

| File | Role |
|---|---|
| `/root/VM.set` (not in the repo) | Written by IT when the VM is provisioned. The source of truth for the service account name, uid, and gid. |
| `init.sh` | Host-level only: reads the service account from `/root/VM.set` and checks it exists on the VM, installs podman + podman-compose, enables `podman-restart.service`, checks the catalog storage is mounted and readable, writes `.env`. Idempotent; safe to re-run. |
| `Dockerfile` | Two stages. The first downloads the `production` branch of [astronomy-commons/data.lsdb.io](https://github.com/astronomy-commons/data.lsdb.io) and [astronomy-commons/lsdb.io](https://github.com/astronomy-commons/lsdb.io), and builds the former with Node (`npm ci && npm run build`); the latter is plain files. The second is Apache httpd 2.4 with the results in `/srv/data.lsdb.io` and `/srv/lsdb.io`. |
| `compose.yaml` | Two services: `app` (Apache on port 8080, with the catalogs bind-mounted read-only) and `monitoring` (the VM's CPU, memory and disks on port 9110). |
| `apache/httpd.conf` | Two Apache virtual hosts on plain HTTP port 8080, chosen by `Host` header. `data.lsdb.io` (the default): the website, and the public catalogs from `/srv/hats/published` as `/hats/` with directory listings (their descriptions come from `published/.htaccess` in the catalog storage, not from this file). The website's own `.htaccess`, from its repository, is read too. `lsdb.io`: the landing page. |
| `monitoring/` | Service VM monitor, copied unchanged from [middle-earth-gadget-monitor](https://github.com/dirac-institute/middle-earth-gadget-monitor). Its image and compose settings (`monitoring/compose.yaml`, pulled into `compose.yaml` with `extends`). See `monitoring/README.md`. |
| `dev-startup.sh` | Local development helper for macOS: runs `docker compose` as your own uid/gid with an empty local catalog directory, since a laptop has neither `VM.set` nor the storage. |
| `SECRETS.md` | Why the service has no secrets, the NFS ownership model, and what to do if it ever gets one. |

## Architecture

```
                   ┌──────────────────────────────────────────┐
  VM reverse  ──►  │  app container: apache (port 8080)        │
  proxy :8080      │    Host: data.lsdb.io                     │
                   │      /        → website (in the image)    │
                   │      /hats/*  → /srv/hats/published ──────┼──► /service/hats-catalogs
                   │    Host: lsdb.io                          │     (NFS, on the VM)
                   │      /        → website (in the image)    │
                   └──────────────────────────────────────────┘

  gadget monitor   ┌──────────────────────────────────────────┐
  (polls every ──► │  monitoring container (port 9110)         │
  minute) :9110    │    /metrics → this VM's CPU, memory,      │
                   │               disks, load (VM's / at      │
                   │               /host, read-only)           │
                   └──────────────────────────────────────────┘
```

## Updating the websites

The sites' source is not in this repo. Every build downloads the current tip
of the `production` branch of each site's repo, named in the `Dockerfile`:

| Site | Source | Branch set by |
|---|---|---|
| data.lsdb.io | `astronomy-commons/data.lsdb.io`, `production` | `DATA_SITE_REF` |
| lsdb.io | `astronomy-commons/lsdb.io`, `production` | `MAIN_SITE_REF` |

Development happens on each site's `main`; `production` is what is live. So
releasing a change to a site needs no commit here:

1. In the site's repo, merge `main` into `production` (a pull request from
   `main` to `production`).
2. On the VM, redeploy (see "Redeploying" below):

   ```bash
   cd /root/middle-earth-lsdb
   podman compose down
   podman compose up -d --build
   ```

Then check `/VERSION` on that site (the checks at the top): it prints the
commit that was built, which should be the tip of the branch. A site whose
branch has not moved is not rebuilt. If `/VERSION` still shows the old commit
after a `down` and `up`, the build reused a cached download; force a fresh
one:

```bash
podman compose down
podman compose build --no-cache app && podman compose up -d
```

For data.lsdb.io this replaces the legacy `npm run build` + `rsync` to epyc +
`scripts/post-deploy.sh`.

**Merging to `production` does not deploy by itself.** Nothing changes on the
VM until someone rebuilds there. And any rebuild, for whatever reason, picks
up whatever is on the `production` branches at that moment, so merge there
only what is ready to go live.

**To go back to an earlier version**, revert the change on the site's
`production` branch and rebuild. To hold a site at one version meanwhile, set its `*_SITE_REF` in the
`Dockerfile` to a tag or a full commit id; set it back to the branch
afterwards. This repo no longer records what is deployed: `/VERSION` on the
running site is the only place that says.

## Redeploying

After the first deployment, every change goes out the same way, whether it
is a change to this repo or a new version of a site:

```bash
cd /root/middle-earth-lsdb
git pull                        # only if this repo changed
./init.sh                       # only if init.sh changed
podman compose down
podman compose up -d --build
```

**The `down` is not optional.** `podman compose up -d --build` builds a new
image, but leaves an existing container running on the old one: the change
is built and never served. `down` removes the containers so that `up`
creates them from the new images. Both sites are unavailable for the few
seconds in between.

To confirm the running container has the change, look inside it, not at the
checkout:

```bash
podman exec lsdb-app cat /srv/data.lsdb.io/VERSION
podman exec lsdb-app grep -n 'Alias /hats' /usr/local/apache2/conf/extra/httpd-custom.conf
```

## Two sites, one container

The VM's reverse proxy sends everything to port 8080, so Apache tells the
sites apart by the `Host` header. **The proxy must pass the original `Host`
through** (`data.lsdb.io`, `lsdb.io`, `www.lsdb.io`); if it rewrites it,
every request gets the default site, data.lsdb.io. The default also answers
for the VM's own name and for `localhost`, which is why the checks above
need `-H 'Host: lsdb.io'` to reach the other one.

The lsdb.io site also answers to `lsdb-alt.astro.washington.edu`, a second
name for the VM, so it can be tested through the proxy before `lsdb.io`
itself is pointed here:

```bash
curl -s https://lsdb-alt.astro.washington.edu/ | wc -c
```

Both sites have the title "LSDB", so compare sizes: the lsdb.io landing page
is about 12 KB and the data.lsdb.io front page about 4 KB. Getting the 4 KB
page here means the proxy is rewriting `Host` (or the container predates
this alias and needs a redeploy).

To add a third site, add a fetch step and a `COPY` in the `Dockerfile` and a
`<VirtualHost>` in `apache/httpd.conf`. A second repo on this VM would
compete for ports 8080 and 9110.

## The catalogs: `/hats/`

`https://data.lsdb.io/hats/<name>/...` is what LSDB clients read, and the
largest part of what this service serves. The data is not in the image or the
repo. It lives on the shire storage server, in `hats/catalogs`
(`/astro/store/shire/hats/catalogs` as seen from arnor or epyc), which IT
mounts on the VM at `/service/hats-catalogs`. `init.sh` names that mount point
(`HATS_DIR`, at the top of the script) and `compose.yaml` bind-mounts it
read-only at `/srv/hats`.

**Only `hats/catalogs/published/` is served.** That directory holds
symlinks, one per public catalog, pointing at the catalogs beside it, and
one file of descriptions for the listing:

```
hats/catalogs/
├── published/                 <- served as https://data.lsdb.io/hats/
│   ├── .htaccess                              (descriptions for the listing)
│   ├── delve -> ../delve
│   ├── erosita -> ../erosita_dr1_erass1       (public name differs)
│   ├── dp1 -> ../dp1/public_parquet           (part of a catalog)
│   └── ...
├── delve/
├── erosita_dr1_erass1/
├── dp1/                       <- the rest of this is not public
└── gaia_dr2/                  <- no link, so no URL
```

A catalog is public if and only if it has a link in `published/`, and the
link's name is its public name. The links are made by hand on a machine
that mounts shire, not on the VM.

- **Publishing a catalog:** put it in `hats/catalogs` and link it from
  `published/`, for example
  `cd hats/catalogs/published && ln -s ../erosita_dr1_erass1 erosita`.
  It is served at once; nothing is restarted. To give it a description in
  the listing, add a line to `published/.htaccess` (below).
- **Unpublishing:** remove its link from `published/`.
- **Links must be relative and stay inside `hats/catalogs`.** The VM mounts
  only that directory, so a link to anywhere else is dangling there (on the
  legacy host they pointed into `/epyc/data3`).
- **The catalog must be readable by everyone.** The web server runs as the
  VM's service account, which is neither the owner nor in the group of these
  files. A catalog that is not world-readable answers 403.
- **Descriptions are in `hats/catalogs/published/.htaccess`**, one line per
  catalog, and show in the listings at once:

  ```
  AddDescription "Rubin Data Preview 1" dp1 dp1/
  AddDescription "DELVE DR2 main catalog" delve/delve_dr2 delve/delve_dr2/
  ```

  `AddDescription` is the only directive read from that file; any other
  line is ignored, and no other `.htaccess` anywhere in the mount is read.
  **A malformed `AddDescription` line (a missing closing quote, or no
  name after the text) makes every URL under `/hats/` answer 500 until it
  is fixed**, catalog files included. After editing, check:
  `curl -s -o /dev/null -w '%{http_code}\n' https://data.lsdb.io/hats/`
  should print 200.

**What this does and does not protect.** The web server only maps URLs into
`published/`, so a catalog with no link there cannot be requested, whatever
else is in the directory. But the links are the whole access list, so:

- Whoever can write to `published/` decides what the world can download. The
  script creates it writable by its owner only; keep it that way.
- A symlink *inside* a published catalog is followed too. Publishing a
  directory publishes everything reachable from it.
- The web server can still read every world-readable file in the mount. For
  data that must not get out (Rubin data-rights releases, for example), do
  not rely on the missing link alone: make it not world-readable (or keep
  it outside `hats/catalogs`), so that a mistaken link answers 403 instead
  of serving it.

## Design choices

**One container, one process.** Both sites are static files, so the container
runs Apache and nothing else. There is no application process to
reverse-proxy to and no `start.sh`.

**The sites are built inside the image.** Nobody builds on a laptop and copies
files to the server. What is deployed is exactly one commit of each site,
the tip of its `production` branch when the image was built, visible at
`/VERSION`.

**Containers for everything.** The only things `init.sh` does on the host are
check the service account, install podman, and check the storage mount. The
service account, SSH, SELinux and the NFS mount are provisioned by IT.

**Nothing is written.** The container keeps no state. Apache's access and
error logs go to the container's stdout/stderr: `podman logs lsdb-app`.

**Service account with fixed uid/gid.** The service account name, uid, and gid
come from IT's `/root/VM.set` on the VM, and flow through `.env` into the
Dockerfile and compose.yaml with no fallback defaults. Nothing about the
account is committed to the repo. Apache runs as that uid, which is the one
that can read the catalogs on the NFS share (`root_squash`; see `SECRETS.md`).

**Port 8080, localhost only.** The container listens on port 8080 and the
compose file binds it to `127.0.0.1:8080`, with ordinary port mapping (no
host networking). The VM's reverse proxy handles TLS termination and routes
external traffic to this port. The one exception is the monitoring
container's port 9110 (see "Monitoring").

**Monitoring is part of every service.** Each service VM runs the same
small monitor container, so the gadget monitor can graph its CPU, memory,
disks and load. It is copied into the repo rather than written per service.

## Service identity: `/root/VM.set`

IT leaves `/root/VM.set` on every VM when it provisions it. It is in tcsh
syntax and names the VM and its service account:

```
set VM=myservice
set VMUSER=astro-myservice
set VMUID=NNNNNNN
set VMGID=NNNNNNNNNN
set VMGECOS="My Service Management User"
```

`init.sh` reads `VMUSER`, `VMUID` and `VMGID` from it. It parses the file and
never runs it, and ignores lines of any other form. It exits if the file is
missing, if any of the three is missing or malformed, or if the account does
not exist on the VM with exactly that uid and primary gid. If `VM` doesn't
match the VM's short hostname, it warns, because the file may have been
copied from another VM. `VMGECOS` is not used.

There is no copy of these values in the repo. If `VM.set` is missing or wrong,
ask PACS via help-astro@uw.edu rather than writing your own.

## Per-host configuration: `.env`

`init.sh` writes the account to `.env` as `SVC_USER`, `SVC_UID` and
`SVC_GID`, along with the host's own FQDN (`SVC_FQDN`), which compose.yaml
uses as the Apache `ServerName` and container hostname, and the catalog
directory (`HATS_DIR`). Podman compose reads `.env` automatically:

```
# Written by init.sh on every run; don't edit.
SVC_USER=astro-myservice
SVC_UID=NNNNNNN
SVC_GID=NNNNNNNNNN
SVC_FQDN=myservice.astro.washington.edu
HATS_DIR=/service/hats-catalogs
```

The Dockerfile and compose.yaml consume these values with no hardcoded
defaults, so running `podman compose` without a populated `.env` fails on the
missing variables. `.env` is gitignored and derived: `init.sh` rewrites it on
every run. Re-run `init.sh` rather than editing it, and never copy it between
hosts.

## VM infrastructure context

DiRAC VMs run Rocky 10 and use podman (not Docker) as the container runtime.
Key things to know:

- **podman-compose** is the compose frontend. It reads the same `compose.yaml`
  format as `docker compose`. Install it from EPEL; `init.sh` handles this.
- **podman-restart.service** must be enabled for `restart: unless-stopped` to
  survive a VM reboot. `init.sh` enables it.
- **The VM's reverse proxy** handles TLS termination and firewall rules.
  The container listens on `127.0.0.1:8080` and does not need to manage TLS or
  open ports itself.
- **Service accounts** exist because the NFS share uses `root_squash`. The
  container process must run as a uid that can read the share. IT creates
  this account on the VM and names it in `/root/VM.set`; `init.sh` checks the
  two agree and exits if they do not.
- **The build needs the network**: Docker Hub for the base images, GitHub for
  the sites' source, and the npm registry for data.lsdb.io's dependencies.

## Rollout to another VM

The procedure above is the whole deployment. On a new VM, confirm:

- `/root/VM.set` exists and names a service account that exists on the VM
  (IT provisions both).
- The VM has network access to Docker Hub, GitHub and the npm registry.
- `/service/hats-catalogs` is mounted, readable by the service account, and
  has a `published/` directory of links to the public catalogs. `init.sh`
  warns if not; the app container will not start if the mount point does
  not exist.
- For production: the VM is listed in the gadget monitor's
  `config/service_vms.toml` (see "Monitoring").

## Monitoring

The `monitoring` container is the gadget monitor's **service VM monitor**. It
serves the VM's CPU, memory, disk and load figures as Prometheus text on
`http://<vm fqdn>:9110/metrics`. The gadget monitor
([middle-earth-gadget-monitor](https://github.com/dirac-institute/middle-earth-gadget-monitor))
polls that every minute and graphs it on its **Service VMs** dashboard.
`monitoring/README.md` lists the metrics and explains each compose setting.

**Keep `monitoring/` identical to the gadget monitor's copy.** Do not edit it
here. To update it, copy the folder over again from the gadget monitor's
repo. The only per-service lines are in `compose.yaml`: `container_name` and
`labels`.

**Port 9110 is reachable from anywhere.** Unlike 8080, it is published
on every interface and does not go through the VM's reverse proxy or TLS,
because the gadget monitor connects to it directly. Podman DNATs the port, so
firewalld does not need to open it. Anyone who can reach the VM can read
these figures. They are resource numbers only, which was judged acceptable.
`monitoring/README.md` explains how to restrict who can read them.

Only the VM's local disks are reported. The catalog storage is NFS, which the
monitor skips on purpose, so its free space does not appear on the dashboard.

### Registering the VM with the gadget monitor

Deploying the container is not enough on its own. The gadget monitor only
polls VMs listed in its `config/service_vms.toml`. Once the service is
running on its production VM:

1. **Check the endpoint from another machine**, using the production VM's
   own FQDN (what `hostname -f` prints on it, which is also `SVC_FQDN` in
   its `.env`):

   ```bash
   curl -s http://<vm fqdn>:9110/metrics | grep source_success
   ```

   Every `source` should report `1`. If it can't connect, the gadget monitor
   can't either. Fix that first.

2. **Open a pull request** against
   [dirac-institute/middle-earth-gadget-monitor](https://github.com/dirac-institute/middle-earth-gadget-monitor).
   It should add one entry to `config/service_vms.toml`:

   ```toml
   [[service_vm]]
   name = "lsdb"               # becomes the `service_vm` label on the dashboard
   address = "<vm fqdn>"       # the production VM's FQDN, as in step 1
   ```

   - `name` should stay stable: renaming it later starts new series and
     breaks the VM's history on the dashboard. It must not match any existing
     `name` in the file.
   - `address` must be the production VM, never a dev or test box.
   - In the PR description, give this repo and paste the step 1 `curl`
     output, so the reviewer knows the endpoint answers.

3. **After it merges and the gadget monitor is redeployed**, the VM
   appears on the **Service VMs** dashboard within a minute or two.

A VM that is retired or renamed needs another PR to remove or change its
entry. Otherwise the dashboard shows it as down.

## Boot persistence

`restart: unless-stopped` only survives reboot if `podman-restart.service` is
enabled, which `init.sh` does. The NFS mount must also come back at boot;
that is IT's `/etc/fstab` entry, not something this repo manages.
