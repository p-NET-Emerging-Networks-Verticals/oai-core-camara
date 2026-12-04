# oai-core-camara

> [!NOTE]
> Part of **TEP (Telco Exposure & Programmability)**, which exposes 5G cores to applications through standard [CAMARA](https://camaraproject.org/) APIs. Start with the **[TEP documentation](https://p-net-emerging-networks-verticals.github.io/tep-architecture/)**: what TEP is, how its repositories fit together, and how to deploy it.
>
> This repository is the **OAI demo**: an OpenAirInterface 5G core with TEP and the CAMARA APIs on one VM, like [free5gc-core-camara](https://github.com/p-NET-Emerging-Networks-Verticals/free5gc-core-camara) for free5GC.

A 5G standalone core for a **real gNB**, with network APIs on top, deployable on one VM with Docker Compose:

- **OpenAirInterface CN5G**: AMF, SMF, UPF (simple switch), NRF, AUSF, UDM, UDR, PCF, and MySQL for the subscribers
- **oai-em**: the TEP (Telco Exposure & Programmability) API. It provisions subscribers, reports their status and location from the core's events, and sets up QoS on the PCF
- **CAMARA APIs** from [camara-tep](https://github.com/p-NET-Emerging-Networks-Verticals/camara-tep), backed by TEP, behind one Swagger UI:
  - Device Reachability Status
  - Device Roaming Status
  - Device Location Verification
  - QoS Profiles
  - Quality-On-Demand

It takes its network functions' configuration from OAI's own deployments in [oai-cn5g-fed](https://github.com/openairinterface/oai-cn5g-fed) (see [License](#license)): the commercial-phone setup, with the QoS of its QoS tutorial.

```
                    ┌──────────────────────────────── VM (Docker) ─────────────────────────────────┐
 gNB ── N2 SCTP 38412 ──▶ AMF ─┐                                                                  │
     ── N3 UDP 2152 ────▶ UPF ─┼── SMF, NRF, AUSF, UDM, UDR, PCF ── MySQL (oai_db)                 │
          (host network)  │    │         ▲ events  ▲ QoS     ▲ subscribers                          │
                          │    └───────── oai-em (TEP API) ─────────────┘                          │
                          ▼                    ▲                                                   │
                   internet (NAT)   CAMARA APIs + Swagger UI ◀── API consumers                     │
                    └──────────────────────────────────────────────────────────────────────────────┘
```

## Requirements

- A VM running **Ubuntu 22.04 or 24.04**, x86-64, with at least 4 vCPU, 8 GB RAM and 20 GB disk. Besides the core, it runs six Java services and MySQL.
- Root access, to install Docker and load the `sctp` and `tun` kernel modules. The UPF runs privileged, on the host's network.
- Internet access during installation (packages, images) and for UE traffic.
- A gNB that can reach the VM over IP (SCTP for N2, UDP for N3), and SIMs whose PLMN, K and OPc you know.

## Install

### 1. Prepare the host (once)

```bash
git clone https://github.com/p-NET-Emerging-Networks-Verticals/oai-core-camara.git
cd oai-core-camara
chmod +x scripts/*.sh
sudo scripts/prepare-host.sh
```

[`prepare-host.sh`](scripts/prepare-host.sh) is safe to run again. It skips what's already done and:

- installs Docker Engine and its compose plugin from Docker's repository, and adds you to the `docker` group (log out and in again afterwards)
- loads `sctp` and `tun` now and at every boot, and turns IPv4 forwarding on

OAI's UPF here is its simple switch, which moves packets in user space: no kernel module to build, unlike free5GC's gtp5g.

### 2. Configure the site

```bash
cp .env.example .env
nano .env               # PLMN, TAC, slice, DNN, UE pool, the addresses the gNB uses
scripts/configure.sh
```

[`.env.example`](.env.example) documents every setting. The ones you will usually change:

| Setting | Example | What it is |
|---|---|---|
| `MCC`, `MNC` | `001`, `01` | PLMN: must match the gNB and the SIMs |
| `TAC` | `000001` | Tracking Area Code, **3-byte hex**: `000064` is TAC 100 |
| `SST`, `DNN` | `1`, `internet` | The single slice (no SD) and the data network (APN) UEs use |
| `N2_IP` | `192.168.10.5` | VM address the gNB connects to for NGAP |
| `N3_IP` | `192.168.20.5` | VM address the gNB sends user traffic to. Can be the same as `N2_IP` |
| `N6_IF`, `N6_GW` | `ens7`, empty | Interface (and gateway) UE traffic reaches the internet by. Empty: the host's default route. See [N6](#n6-internet-access-for-ues) |
| `API_BIND_IP` | `0.0.0.0` | Where the APIs are published. See [Security](#security) |

Left empty, `N2_IP` and `N3_IP` take the address of the interface that holds the default route, and the database passwords are generated.

[`configure.sh`](scripts/configure.sh) checks the values, tests internet access through N6, checks that every quality profile has its QoS on the PCF, and renders `config/config.yaml` (every OAI network function) and `config/oai-em.yaml` from [`templates/`](templates/). Run it again after every change to `.env`, then restart the stack.

#### N3: the UPF on the host's network

The SMF tells the gNB where to send user traffic: the address of the UPF's N3 interface. So the UPF runs on the host's network, and listens on the interface that holds `N3_IP`. The gNB sends GTP-U straight to the VM, with no NAT and no route to the core's Docker network. `N3_IP` must therefore be an address of the VM itself; `configure.sh` refuses any other. The AMF is in a container, and N2 reaches it through a port Docker publishes on `N2_IP`.

#### N6: internet access for UEs

UE traffic leaves the UPF's `tun0` and is NATed to the address of the N6 interface: `N6_IF`, or else the interface of the default route. With one network that just works. On a VM with **several default routes** (one per DHCP interface), the kernel uses whichever comes first. That may have no internet, or may not be the interface the UPF NATs to. UEs then register and get an address, but no data. `configure.sh` warns when it sees several default routes or can't reach `UE_DNS`.

To choose the interface, find the ones with internet access:

```bash
for i in $(ls /sys/class/net); do ping -c1 -W2 -I $i 8.8.8.8 >/dev/null 2>&1 && echo $i; done
```

Then set `N6_IF` (and `N6_GW` if the interface has no DHCP default route) in `.env` and run:

```bash
scripts/configure.sh
sudo scripts/n6.sh install    # routes UE traffic through N6_IF now and at every boot (oai-core-n6.service)
sudo scripts/n6.sh check      # shows where a UE's packet goes, and pings UE_DNS through N6_IF
```

[`n6.sh`](scripts/n6.sh) routes only packets that come from `tun0` through `N6_IF`. Everything else keeps the host's routing: the host's own traffic, and replies to the gNB and to API clients. After changing `N6_IF` or `N6_GW`, run `sudo scripts/n6.sh up`. `sudo scripts/n6.sh uninstall` removes the routing and the service.

### 3. Start, before the gNB

```bash
docker compose up -d
docker compose ps        # every service "Up"; mysql and oai-em "healthy"
```

The first start pulls a few GB of images.

**Start the core before the gNB, and wait until `oai-em` is healthy before UEs attach.** oai-em learns a UE's state only from the AMF's and SMF's events, and it is healthy once it has subscribed to all of them. OAI can't be asked for a UE's current state. A UE that attached earlier is unknown to TEP until it registers again, for example after airplane mode on and off.

### 4. Add subscribers

Register one subscriber per SIM with the TEP API of oai-em, `http://<host>:8080/tep-api/v1` (`<host>` is `API_BIND_IP`, or the VM's address when that is `0.0.0.0`):

```bash
curl -i -X POST http://<host>:8080/tep-api/v1/subscriber \
  -H 'Content-Type: application/json' -d '{
    "imsi": "001010000000001",
    "phoneNumber": "+306912345678",
    "permanentKeyValue": "8baf473f2f8fd09487cccbd7097c6862",
    "opcValue": "8e27b6af0e692e750f32667a3b14605d",
    "authenticationManagementField": "8000",
    "dataNetworks": [{"dnn": "internet", "sst": "1"}]
  }'
# HTTP/1.1 201 Created
# Location: http://<host>:8080/tep-api/v1/subscriber/6731f0c2a4b5c6d7e8f90123
```

- **From your SIM provider:**
  - `imsi`, which must start with `MCC` and `MNC` from `.env`;
  - `permanentKeyValue` (K, 32 hex digits) and `opcValue` (OPc, 32 hex digits);
  - `authenticationManagementField` (AMF, 4 hex digits, usually `8000`).
- **`phoneNumber`** is the number the CAMARA APIs find the subscriber by. Write it in international format; TEP reads it back as digits only, without the `+`.
- **`dataNetworks`** takes `DNN` and `SST` from `.env`. Leave out `sd`, because the slice has none.

oai-em writes the subscriber into the UDR's tables in MySQL. The OAI core has no web UI, so TEP is how subscribers are managed. The defaults are 5G-AKA with Milenage, and for the data network IPv4, 5QI 9 and 1 Gbps each way. An IMSI or phone number that already exists is rejected with a `409`. To check or change a subscriber:

```bash
curl -s http://<host>:8080/tep-api/v1/subscriber                       # list, with each subscriber's id
curl -s -X POST http://<host>:8080/tep-api/v1/subscriber/retrieve \
  -H 'Content-Type: application/json' -d '{"phoneNumber":"+306912345678"}'  # one subscriber, by phone number
curl -i -X PUT http://<host>:8080/tep-api/v1/subscriber/<id> ...       # replace (same body as the create)
curl -i -X DELETE http://<host>:8080/tep-api/v1/subscriber/<id>
```

The Swagger UI at `http://<host>:8080/` lets you try every operation from the page. TEP takes only OPc: if your provider gives OP instead, derive OPc from K and OP.

### 5. Connect the gNB

Configure the gNB with:

- AMF address `N2_IP`, port 38412
- PLMN `MCC`/`MNC`, TAC (as a number: `000064` hex = 100), slice SST
- if the gNB sends NGAP or GTP-U from an address the VM would route elsewhere (e.g. separate N2/N3 networks), add host routes on the VM so the replies go back through the right interface

`docker logs -f oai-amf` shows the gNB's NG Setup and every UE registration. See [TROUBLESHOOTING.md](TROUBLESHOOTING.md) if it doesn't connect.

### 6. Register the cells

Device Location Verification answers from the coverage area of the UE's serving cell. The AMF reports which cell a UE is in, but not where that cell is. Register each cell of the gNB with oai-em, giving its centre and a radius in metres:

```bash
curl -i -X POST http://<host>:8080/tep-api/v1/cell \
  -H 'Content-Type: application/json' -d '{
    "name": "site-a-cell-1",
    "plmn": {"mcc": "001", "mnc": "01"},
    "nci": "000000010",
    "center": {"lat": 37.9838, "lon": 23.7275},
    "radius": 500
  }'
# HTTP/1.1 201 Created
# Location: http://<host>:8080/tep-api/v1/cell/00101-000000010
```

- `plmn` is `MCC` and `MNC` from `.env`.
- `nci` is the cell's 36-bit NR Cell Identity in 9 hex digits. A cell's id is `MCCMNC-nci`, here `00101-000000010`.
- `center` and `radius` describe the area the cell covers: the antenna's position and roughly how far it reaches. Location Verification compares this circle with the area it is asked about, so a radius that is too large gives `PARTIAL` instead of `TRUE` or `FALSE`.

**Finding the NCI.** The simplest way is to let the core report it. With a UE registered through the cell, ask TEP where the UE is:

```bash
curl -s -X POST http://<host>:8080/tep-api/v1/subscriber/location \
  -H 'Content-Type: application/json' -d '{"phoneNumber":"+306912345678"}'
# {"cellId":"00101-000000010","lastUpdated":"…"}
```

The NCI is the part after the `-`. Until the cell is registered, the answer has no `center` or `radius`; once it is registered, they appear. You can also work the NCI out from the gNB's configuration: NCI = gNB ID × 2^(36 − gNB ID length) + cell ID. For example, gNB ID `1` with a 32-bit gNB ID length and cell ID `0` gives `0x000000010`.

Cells can be added at any time, for example for a new gNB. To list, change or remove them:

```bash
curl -s http://<host>:8080/tep-api/v1/cell
curl -i -X PUT http://<host>:8080/tep-api/v1/cell/00101-000000010 ...   # same body as the create
curl -i -X DELETE http://<host>:8080/tep-api/v1/cell/00101-000000010
```

## What's published

| Port | Service | |
|---|---|---|
| `N2_IP`:38412/sctp | AMF | NGAP from the gNB |
| `N3_IP`:2152/udp | UPF | GTP-U from the gNB (the UPF listens on the host itself) |
| 8080 | oai-em | TEP API, Swagger UI at `/` |
| **9090** | **CAMARA** | **Swagger UI for all CAMARA APIs, and the APIs themselves** |
| 9091–9095 | CAMARA | Device Reachability Status, Device Roaming Status, Location Verification, QoS Profiles, Quality-On-Demand, each with its own Swagger UI |

The management ports are published on `API_BIND_IP`. The UPF's PFCP (8805/udp) is on the host's side of the core's Docker network, 192.168.70.129.

## CAMARA APIs

Open `http://<host>:9090` and pick an API at the top: every operation can be tried from the page. Or call them directly:

```bash
# Is the device reachable, and how?
curl -s -X POST http://<host>:9090/device-reachability-status/v1/retrieve \
  -H 'Content-Type: application/json' -d '{"device":{"phoneNumber":"+306912345678"}}'
# {"lastStatusTime":"…","reachable":true,"connectivity":["DATA"]}

# Is it roaming?
curl -s -X POST http://<host>:9090/device-roaming-status/v1/retrieve \
  -H 'Content-Type: application/json' -d '{"device":{"phoneNumber":"+306912345678"}}'
# {"lastStatusTime":"…","roaming":false}

# Is it within 2 km of this point?
curl -s -X POST http://<host>:9090/location-verification/v3/verify \
  -H 'Content-Type: application/json' \
  -d '{"device":{"phoneNumber":"+306912345678"},"area":{"areaType":"CIRCLE","center":{"latitude":37.9838,"longitude":23.7275},"radius":2000}}'
# {"verificationResult":"TRUE","lastLocationTime":"…"}

# Which QoS profiles are there?
curl -s -X POST http://<host>:9090/qos-profiles/v1/retrieve-qos-profiles \
  -H 'Content-Type: application/json' -d '{}'

# 10 minutes of QOS_2 for the device's traffic with 198.51.100.0/24
curl -s -X POST http://<host>:9090/quality-on-demand/v1/sessions \
  -H 'Content-Type: application/json' -d '{
    "device": {"phoneNumber": "+306912345678"},
    "applicationServer": {"ipv4Address": "198.51.100.0/24"},
    "qosProfile": "QOS_2",
    "duration": 600
  }'
# {"sessionId":"…","qosStatus":"AVAILABLE","qosProfile":"QOS_2","duration":600,…}
curl -i -X DELETE http://<host>:9090/quality-on-demand/v1/sessions/<sessionId>
```

Notes:

- **Location is where the UE registered.** OAI's AMF reports a UE's cell when it registers and at handover, not when an idle UE moves. In a single-gNB lab that's exact. The answer compares the requested area with the coverage of that cell, so the cell must be registered with oai-em with its centre and radius (see [Register the cells](#6-register-the-cells)).
- **An idle UE shows as connected.** OAI's AMF doesn't report a UE going idle, so Device Reachability Status keeps reporting `DATA` connectivity until the UE deregisters, or the AMF finds it unreachable (about an hour).
- **Quality-On-Demand** needs the device registered with a data session: TEP gives the PCF the session's IPv4 address.
  - **What is enforced:** the UPF polices each flow's maximum bit rate. The guaranteed rate reaches the gNB, which decides whether it can honour it.
  - **False success:** a session can be `AVAILABLE` while the core refused the flow, since OAI reports nothing back in that case. `docker logs oai-smf` then shows it.
  - **End of session:** the session ends when its duration runs out, when it is deleted, or when the UE's data session ends.
- **Quality profiles** are `QOS_1` to `QOS_4` (GBR, 5QI 1–4; guaranteed and maximum rate each way: `QOS_1` 2 and 3 Mbps, `QOS_2` and `QOS_3` 10 and 40 Mbps, `QOS_4` 2 and 4 Mbps) and `QOS_5` to `QOS_8` and `QOS_69` (non-GBR, by 5QI). See [Changing the quality profiles](#changing-the-quality-profiles).
- **SIM Swap and Device Swap aren't included.** OAI's AMF never exposes a device's IMEI, so oai-em answers `/subscriber/swaps` with 501.
- **No access tokens.** The APIs run with `AUTH_ENABLED=false`. camara-tep supports OAuth2 with Keycloak: see its README to turn it on.

## Operations

```bash
docker compose ps                         # status
docker compose logs -f --since 5m oai-smf # logs of one service
docker compose restart oai-smf            # restart one service (drops its sessions; oai-em restarts with it)
docker compose down                       # stop everything; subscribers stay in the dbdata volume
```

**Restarting the AMF or SMF.** They keep oai-em's event subscriptions in memory only. `docker compose restart oai-amf` (or `oai-smf`) restarts oai-em too, which subscribes again. After a restart any other way, run `docker compose restart oai-em`.

**Changing the configuration:** edit `.env`, or `templates/` and `config/pcf/` for settings that aren't in `.env`, then:

```bash
scripts/configure.sh
docker compose up -d --force-recreate
```

### Changing the quality profiles

Each profile lives in two places, which must agree:

- [`templates/oai-em.yaml`](templates/oai-em.yaml): what TEP, and so QoS Profiles, offers.
- [`config/pcf/qos_references/qos_references.yaml`](config/pcf/qos_references/qos_references.yaml): the QoS the PCF applies for a session that names the profile.

Use the same name, 5QI and rates in both, and only standardized 5QIs (TS 23.501 table 5.7.4-1). `configure.sh` refuses a profile without a reference of the same name and 5QI. Then run `docker compose up -d --force-recreate oai-em oai-pcf`.

### Image versions

The tags are pinned in `docker-compose.yaml` and can be overridden in `.env` (`OAI_*_IMAGE`, `OAI_EM_IMAGE`, `CAMARA_*_TAG`, ...).

The OAI network functions are `develop` builds from late November 2026, pinned by digest. The release v2.2.2 lacks fixes that Quality-On-Demand needs:

- **PCF:** it passes an uplink flow rule (`permit in ...`) to the SMF unconverted, and the SMF then widens the QoS to all of the UE's traffic. It also keeps the QoS of an ended AF session for the UE's later sessions.
- **SMF:** fixes to looking up and reusing QoS flows.

Move to a release that includes them when there is one.

## Security

This is a lab and integration setup:

- **Nothing on the published ports asks for credentials.** oai-em returns subscribers' **K and OPc** in plain text, and the CAMARA APIs reveal any subscriber's status and location, and change their QoS. Set `API_BIND_IP` to a management address that only trusted hosts reach, or firewall ports 8080 and 9090–9095.
- **The database passwords** are in `.env` and `config/config.yaml`; MySQL isn't published outside the core's Docker network.
- **The UPF runs privileged on the host's network**, so that the gNB reaches it on the VM's own address. It adds `iptables` rules for the UE pool (a SNAT rule, and FORWARD rules for `tun0`).

## Repository layout

```
docker-compose.yaml      every service; host addresses and ports from .env
.env.example             site settings, documented: copy to .env
templates/config.yaml    every OAI NF's configuration, with ${VARIABLES} from .env
templates/oai-em.yaml    oai-em's home PLMN and quality profiles
config/pcf/              the PCF's policies: the default (5QI 9), and the quality profiles' qos_references
config/mysql/oai_db.sql  the tables of oai_db, created when the database volume is new
config/*.yaml            what configure.sh renders (git-ignored)
camara/swagger-ui/       nginx and Swagger UI configuration for the shared CAMARA UI on port 9090
scripts/prepare-host.sh  Docker, kernel modules, forwarding (Ubuntu 22.04/24.04)
scripts/configure.sh     checks .env and renders config/ from templates/
scripts/n6.sh            routes UE traffic to the internet through N6_IF, and checks it (run with sudo)
TROUBLESHOOTING.md       gNB connection, data path, TEP state, QoS, MySQL
```

## License

Licensed under the [Apache License, Version 2.0](LICENSE). Copyright 2026 P-NET New Generation Emerging Networks & Verticals Private Company.

The network functions' configuration, the PCF policies and the database schema are derived from [oai-cn5g-fed](https://github.com/openairinterface/oai-cn5g-fed) (Copyright of OpenAirInterface Core Network Authors) and keep its license, the [Collaborative Standards Software License v1.0](LICENSES/CSSL-v1.0.txt), as each file's header says. The shared Swagger UI is adapted from [camara-tep](https://github.com/p-NET-Emerging-Networks-Verticals/camara-tep), and the scripts from [free5gc-core-camara](https://github.com/p-NET-Emerging-Networks-Verticals/free5gc-core-camara). Each file changed from them carries a notice of the change, and [NOTICE](NOTICE) lists what was taken and how it was changed. The container images it runs are under their own licenses, also listed in [NOTICE](NOTICE).
