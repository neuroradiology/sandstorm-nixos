# Sandstorm for Nix

[Sandstorm](https://sandstorm.org) is a self-hosted platform for running web
apps: you install apps from the App Market and every document, chat or notebook
you create runs in its own sandbox. This flake installs it the way
`curl https://install.sandstorm.org | bash` does, but reproducibly — the
upstream bundle is pinned and hash-checked, configuration is declarative, and
upgrades are a version bump rather than a background self-updater.

It works on NixOS (via the module, with or without flakes) and on any other
Linux with Nix installed (via the installer app).

## Install on NixOS

Sandstorm is a *service*, not a program: it needs its own user, a systemd unit
and a writable data directory, so it installs like `services.nginx` does rather
than like a package in `environment.systemPackages`. Nothing needs downloading —
Nix fetches this repository, and the module lives inside that checkout.

### 1. Describe Sandstorm in its own file

```nix
# /etc/nixos/sandstorm.nix
{ ... }:

let
  # v0.1 is a tagged release: it fixes the version you get.
  sandstorm = builtins.fetchGit {
    url = "https://github.com/neuroradiology/sandstorm-nix-flake";
    ref = "refs/tags/v0.1";
  };
in
{
  imports = [ "${sandstorm}/nix/module.nix" ];

  services.sandstorm.enable = true;
}
```

That is a complete install: it serves `http://localhost:6080`, listens on
loopback only, and exposes nothing to the network.

This file is a NixOS module: `{ ... }:` takes the module arguments and the
attribute set below it sets options. `"${sandstorm}/nix/module.nix"` points at a
file inside the checkout Nix just fetched — you never copy it anywhere.

### 2. Import it

Add one entry to the `imports` list of `/etc/nixos/configuration.nix`:

```nix
# /etc/nixos/configuration.nix
{ config, pkgs, ... }:

{
  imports = [
    ./hardware-configuration.nix
    ./sandstorm.nix          # ← the file from step 1
  ];

  # … the rest of your configuration, unchanged …
}
```

### 3. Build and switch

```console
# nixos-rebuild build    # builds without activating, to check it evaluates
# nixos-rebuild switch
```

Open <http://localhost:6080> and log in as **Alice** — or create a real admin
account:

```console
# sandstorm admin-token
# → open http://localhost:6080/setup/token/<token>  (valid 15 minutes)
```

### Putting it on a domain

Replace the `services.sandstorm` line in `sandstorm.nix` with:

```nix
  services.sandstorm = {
    enable = true;
    baseUrl = "https://sandstorm.example.com";   # the URL users will visit
    bindIp = "0.0.0.0";
    openFirewall = true;
  };
```

`baseUrl` has to match the URL people actually visit — scheme, host and port —
because Sandstorm builds every link from it; a mismatch is the usual reason a
server loads but refuses to let you log in. Apps are served from subdomains of
`*.<host of baseUrl>`, so that wildcard needs a DNS record (`*.localhost` already
resolves, which is why the localhost default works). For `https://` you also
need something serving TLS — see [HTTPS](#https) below.

On a non-default port the wildcard carries that port too (`*.localhost:6080`),
which the module derives for you. If you set `wildcardHost` by hand, include the
port: Sandstorm builds each grain's iframe URL and its `frame-src` CSP rule from
it verbatim, and without the port the browser looks on port 80 and the app never
loads.

### If you already use flakes

```nix
# flake.nix
{
  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-24.11";
  inputs.sandstorm.url = "github:neuroradiology/sandstorm-nix-flake";
  inputs.sandstorm.inputs.nixpkgs.follows = "nixpkgs";

  outputs = { self, nixpkgs, sandstorm, ... }: {
    nixosConfigurations.server = nixpkgs.lib.nixosSystem {
      system = "x86_64-linux";
      modules = [
        ./configuration.nix
        ./hardware-configuration.nix
        sandstorm.nixosModules.default
        {
          services.sandstorm.enable = true;
        }
      ];
    };
  };
}
```

Keep `nixpkgs` on the release you are already running, or the first flake
rebuild will upgrade the whole system; `follows` stops the sandstorm input from
dragging in a second nixpkgs. Then `nixos-rebuild switch --flake /etc/nixos#server`.

As in the steps above, the `services.sandstorm` block can live in its own file:
put just the options in `/etc/nixos/sandstorm.nix` (no `let`, no `imports` — the
module comes from the input) and add `./sandstorm.nix` to the `modules` list. The
domain block from above goes in whichever place you keep the options.

If you are starting from a machine with no flake at all, the flake ships the
above as a template:

```console
# cd /etc/nixos
# nix flake init -t github:neuroradiology/sandstorm-nix-flake
# nixos-rebuild switch --flake /etc/nixos#default
```

It expects to sit next to your existing `configuration.nix` and
`hardware-configuration.nix`, and names the configuration `default` because a
template cannot know your hostname.

`nix flake check` evaluates every `nixosConfiguration` as a complete system, so
it only passes for a real machine config. To check the module itself:

```console
$ nix flake check github:neuroradiology/sandstorm-nix-flake
```

## Install on any other Linux with Nix

```console
$ sudo $(command -v nix) run github:neuroradiology/sandstorm-nix-flake -- \
      -b https://sandstorm.example.com -e
```

This creates the `sandstorm` service user, installs the bundle into
`/opt/sandstorm`, writes `sandstorm.conf`, and installs and starts a systemd
unit. `sandstorm-install -h` lists the flags (`-d DIR`, `-p PORT`, `-b URL`,
`-e`, `-u USER`, `-n` for no systemd, `-P` to disable dev accounts).

## What gets installed

```
/opt/sandstorm/
├── sandstorm.conf          # generated, root-owned
├── sandstorm-314/          # the bundle, copied from the Nix store
├── latest -> sandstorm-314
├── sandstorm -> latest/sandstorm
├── tmp/
└── var/
    ├── log/                # sandstorm.log
    ├── pid/
    ├── mongo/              # database
    └── sandstorm/          # apps, grains, downloads, keys, backups
```

Everything lives under `installDir`, and all data is in its `var/`
subdirectory — not in `/var`. Back it up with `sudo sandstorm backup`, or by
copying `var/` while the service is stopped.

The bundle is copied out of the Nix store once per version, because Sandstorm's
launcher requires a writable tree next to its data and cannot run from a
read-only store path. Bundles from previous versions are pruned on upgrade.

The service runs as root — Sandstorm needs `mount`, `chroot` and namespace
privileges to build its sandbox — and drops to the `sandstorm` user before
running anything of its own. `sandstorm` and `spk` are on `PATH` for
administration (`sudo sandstorm status`, `sudo spk ...`). Stop the server with
`systemctl stop sandstorm`, since the unit restarts the daemon if it disappears.

## Options

| Option | Default | Meaning |
| --- | --- | --- |
| `enable` | `false` | Enable the service. |
| `package` | pinned bundle | Sandstorm bundle to run. |
| `installDir` | `/opt/sandstorm` | Bundle, config and data location. |
| `port` | `6080` | Plain HTTP port (`PORT`). |
| `httpsPort` | `null` | HTTPS port (`HTTPS_PORT`), when Sandstorm terminates TLS itself. |
| `mongoPort` | `6081` | Port for the bundled MongoDB (`MONGO_PORT`). |
| `bindIp` | `127.0.0.1` | Listen address (`BIND_IP`). |
| `baseUrl` | `http://localhost:6080` | URL users visit (`BASE_URL`). |
| `wildcardHost` | `*.<baseUrl host>[:port]` | Hostname apps are served from (`WILDCARD_HOST`). |
| `smtpListenPort` | `30025` | Inbound email for apps (`SMTP_LISTEN_PORT`). |
| `serverUser` | `sandstorm` | Unprivileged account Sandstorm and apps run as. |
| `allowDevAccounts` | `true` | Passwordless "Alice"/"Bob" logins, as upstream defaults. |
| `allowDemoAccounts` | `false` | Temporary demo accounts. |
| `sandcats.enable` | `false` | Offer sandcats.io dynamic DNS in the admin UI. |
| `extraConfig` | `{}` | Extra `sandstorm.conf` keys, e.g. `{ ALLOW_DEMO_ACCOUNTS = true; }`. |
| `openFirewall` | `false` | Open `port`/`httpsPort`. |

## HTTPS

1. **Reverse proxy** (recommended): leave `httpsPort` unset, keep
   `bindIp = "127.0.0.1"`, set `baseUrl` to the public HTTPS URL, and let nginx
   or Caddy terminate TLS. See Sandstorm's
   [reverse proxy guide](https://docs.sandstorm.org/en/latest/administering/reverse-proxy/);
   the wildcard subdomain has to be proxied too.
2. **sandcats.io**: `sandcats.enable = true; httpsPort = 443; bindIp = "0.0.0.0";`
   then register a free `*.sandcats.io` name from the admin UI, which also gets
   you an automatically renewed certificate.
3. **Your own certificate**: place it under `var/sandstorm/` as Sandstorm's docs
   describe and set `httpsPort`.

## Upgrading

Sandstorm's self-updater is disabled (`UPDATE_CHANNEL=none`), so upgrades come
from here.

**If you import the module with `fetchGit`:** bump the `ref` to a newer tag from
the repository's tags page, then `nixos-rebuild switch`.

**If you vendor or fork this flake:** bump the pin with the script in the repo:

```console
$ bash nix/update-pin.sh          # rewrites version, sandstormBuild and hash
$ bash nix/update-pin.sh --check  # or: report whether a newer build exists
```

Either way the module restarts the service and prunes the old bundle; your data
is untouched and Sandstorm migrates its own database on start.

### Keeping up with upstream

The pin can move on its own. A scheduled workflow
(`.github/workflows/update-sandstorm.yml`) asks the release channel once a day,
and when upstream publishes a new build it rewrites `nix/package.nix`, builds
the bundle to prove the hash and layout are good, and opens a pull request.
Merging that pull request is the only manual step — plus tagging a release if
tag-pinned installs should see it too.

To have `nixos-rebuild switch` pick those merges up without editing anything,
track the branch instead of a tag:

```nix
    ref = "refs/heads/main";
```

Each rebuild then re-resolves `main`, so a merged bump reaches the server on the
next switch. The trade is that a rebuild can change what runs without you having
reviewed it — keep the tag form if you would rather upgrade deliberately.

## Notes

* **x86_64 Linux only** — upstream publishes no other build.
* **Inbound email** arrives on `smtpListenPort` (30025), not 25; forward to it
  from your MTA if you want apps to receive mail.
* **`spk dev`** (app development) needs `/dev/fuse`, which the service leaves
  available.
* **Disk use**: a few hundred MB per installed bundle version, plus your data.

## Repository layout

```
flake.nix          # packages, apps, overlay, nixosModules, templates
default.nix        # lets the repository be imported as a directory
nix/package.nix    # the pinned upstream bundle (fetchurl + hash)
nix/update-pin.sh  # bumps that pin to the newest upstream build
nix/module.nix     # services.sandstorm: user, dirs, config, systemd unit, CLI
nix/installer.nix  # sandstorm-install: imperative install for non-NixOS hosts
templates/default/ # starting point for `nix flake init -t`
.github/workflows/ # scheduled pin bump, opened as a pull request
```
