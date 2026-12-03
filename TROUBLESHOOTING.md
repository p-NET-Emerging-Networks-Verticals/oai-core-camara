# Troubleshooting

## Logs

Every service logs to stdout:

```bash
docker logs -f oai-amf        # or oai-smf, oai-upf, oai-pcf, oai-em, camara-qualityondemand, ...
docker compose logs -f --since 5m
```

The network functions log at `info` (`log_level` in [templates/config.yaml](templates/config.yaml)). For more, set `general: debug`, run `scripts/configure.sh` and recreate the service.

## The gNB can't connect (no NG Setup)

- `docker logs oai-amf | grep -i ngsetup` should show `Received NGSetupRequest message`. If not:
  - `N2_IP` in `.env` must be the address the gNB is configured to reach, and `scripts/configure.sh` must have been run after changing it.
  - `lsmod | grep sctp`: the `sctp` module must be loaded (`scripts/prepare-host.sh` does it).
  - A host firewall must let 38412/sctp in from the gNB.
- `Unknown PLMN`, or `not included in the common PLMNs`: `MCC`, `MNC` and `TAC` in `.env` must match the gNB's configuration, and so must `SST`. `TAC` is hex: TAC 100 is `000064`.
- The gNB sources NGAP from an address the VM routes elsewhere (e.g. a separate N2 network): add a host route to the gNB's address through the N2 interface. Docker's published port answers from `N2_IP`, and the replies must leave through the same network.

## The UE doesn't register

- The subscriber must exist in TEP with the SIM's IMSI, K and OPc: `curl -s http://<host>:8080/tep-api/v1/subscriber`.
- `MAC failure` in `docker logs oai-amf`: wrong K or OPc (or the SIM uses OP: TEP takes OPc).
- A synchronisation failure: the SIM's sequence number is ahead of the core's. The UDM resynchronises on its own, and the next attempt normally succeeds. oai-em never writes the sequence number after creating the subscriber, so it doesn't cause this.
- The IMSI must start with `MCC` and `MNC`, and the subscriber's data network must be `DNN` and `SST` from `.env`, without `sd`.

## UE registers, but no data

- **N4: the SMF must have associated with the UPF.** `docker logs oai-smf | grep -i "association setup"` should show the UPF's request from 192.168.70.129. If not, check that a host firewall lets traffic in on the core's bridge (`ufw allow in on oai-core`), and `docker logs oai-upf`.
- **N3:** `N3_IP` must be the address the gNB sends GTP-U to (the SMF gives the gNB this address). `sudo ss -ulpn | grep 2152` should show the UPF on the host, and `sudo tcpdump -ni any udp port 2152` packets from the gNB while the UE sends traffic.
- **Forwarding and N6:** `sysctl net.ipv4.ip_forward` must be 1, and `sudo iptables -S FORWARD | grep tun0` should show the UPF's two ACCEPT rules. `sudo scripts/n6.sh check` shows where a UE's packet would go, the UPF's NAT rule, and whether `UE_DNS` answers through N6.
- **Several default routes** (`ip route show default`, one per DHCP interface): the UE's traffic leaves by the first one, which may not reach the internet or may not be the interface the UPF NATs to. Set `N6_IF` to an interface with internet access, run `scripts/configure.sh`, `docker compose up -d --force-recreate oai-upf` and `sudo scripts/n6.sh install` (see [N6 in the README](README.md#n6-internet-access-for-ues)).
- `DNN` in `.env` must match the APN/DNN the UE asks for. A phone that also asks for `ims` gets that session refused, which is harmless.
- **MTU.** The SMF gives UEs an MTU of 1400, leaving room for the 44 bytes GTP-U adds. A gNB link to the VM with a lower MTU fragments every large packet.

## TEP doesn't know a UE that is attached

`/subscriber/status` answers `DEREGISTERED` and `/subscriber/location` 404 for a UE that has data:

- **It attached before oai-em subscribed to the core's events.** oai-em is told about registrations and data sessions as they happen; OAI can't be asked about the past. Register the UE again (airplane mode on and off). Next time, start the gNB once `docker compose ps` shows `oai-em` healthy.
- **The AMF or SMF restarted without oai-em.** They forget oai-em's subscriptions. oai-em checks every 2 seconds and subscribes again, but a quicker restart goes unnoticed: `docker compose restart oai-em`, then register the UE again.
- `docker inspect -f '{{.State.Health.Status}}' oai-em` must be `healthy`. `docker logs oai-em | grep -iE "subscri|answering"` shows each subscription made or refused, and the AMF or SMF not answering.

## Quality-On-Demand

- `422 SERVICE_NOT_APPLICABLE`: the device isn't registered with a data session that TEP knows of (see above).
- `400` on `qosProfile`: the profile doesn't exist in TEP. The names are in [templates/oai-em.yaml](templates/oai-em.yaml).
- **The session is `AVAILABLE`, but the traffic is unchanged.** The PCF accepted the session, but the SMF or gNB may not have applied it, and OAI reports nothing back. Look at `docker logs oai-smf` around the time of the create (PFCP session modification, N1N2 message transfer) and at the gNB's logs for the new QoS flow. Only the maximum bit rate is enforced by the UPF; a guaranteed rate is up to the gNB.
- **A profile is listed, but sessions with it fail:** its name must also be in [config/pcf/qos_references](config/pcf/qos_references/qos_references.yaml), with the same 5QI (`scripts/configure.sh` checks), and `docker logs oai-pcf | grep -i "qos reference"` must not show it as invalid.

## MySQL

**`Access denied` in the logs of oai-udr or oai-em**, after changing `DB_PASSWORD` or `DB_ROOT_PASSWORD`: MySQL took the passwords when its volume was created, and keeps them. Put the old ones back in `.env`, or change them in MySQL (`docker exec -it mysql mysql -uroot -p`, then `ALTER USER`).

**Starting from an empty database** deletes every subscriber and oai-em's cells:

```bash
docker compose down
docker volume ls | grep dbdata             # <project>_dbdata, e.g. oai-core-camara_dbdata
docker volume rm oai-core-camara_dbdata
docker compose up -d
```
