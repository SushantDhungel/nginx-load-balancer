# Nginx Load Balancer (three-VM lab)

A hands-on lab where **Nginx on one VM spreads HTTPS traffic across two backend web servers**, takes a failed node out of rotation automatically, and logs which node answered each request. The backends accept connections only from the load balancer.

Every claim in this README is backed by a screenshot from my own run of the lab.

---

## Architecture

```mermaid
flowchart LR
    Client["Host machine<br/>192.168.100.32<br/>lb.test"]
    LB["Load balancer<br/>192.168.100.164<br/>Nginx, TLS termination"]
    N1["node1<br/>192.168.100.162<br/>Nginx, static page"]
    N2["node2<br/>192.168.100.163<br/>Nginx, static page"]

    Client -->|"HTTPS 443 (HTTP 80 redirects to 443)"| LB
    LB -->|"HTTP 80, round robin"| N1
    LB -->|"HTTP 80, round robin"| N2
```

TLS ends at the load balancer. The browser never learns which node answered; only the load balancer's access log records it.

**What happens on one request:**

1. The browser resolves `lb.test` to `192.168.100.164` and connects to port 443 (port 80 gets a `301` redirect to HTTPS).
2. Nginx picks a node from the pool (round robin by default) and opens a **second** TCP connection to it on port 80, adding the forwarding headers.
3. The node answers Nginx. In the node's log, the peer is always the load balancer, never the real client.
4. Nginx relays the response. The chosen node appears in the load balancer's log as `$upstream_addr`.
5. If the chosen node refuses the connection, `proxy_next_upstream` retries on the other node before the client sees anything. A background health check also removes a dead node from the pool.

## Machines

| Role | Hostname | IPv4 | Responsibility |
|---|---|---|---|
| Load balancer | `loadbalancer` | 192.168.100.164 | TLS termination, routing, health checks |
| Node 1 | `node1` | 192.168.100.162 | Backend (Nginx, static page) |
| Node 2 | `node2` | 192.168.100.163 | Backend (Nginx, static page) |
| Host (client) | n/a | 192.168.100.32 | Browser and `curl` tests |

**Environment:** three Fedora Server VMs in VirtualBox on the `192.168.100.0/24` network, Nginx 1.30.7, firewalld, SELinux enforcing.

## Repository structure

```
nginx-load-balancer/
├── README.md
├── setup.sh                         # automates one machine: ./setup.sh node1 | node2 | lb
├── .gitignore                       # keeps TLS keys out of git
├── loadbalancer/
│   ├── loadbalancer.conf            # -> /etc/nginx/conf.d/        (TLS, routing, logs)
│   ├── upstream.conf                # -> /etc/nginx/conf.d/        (the pool; managed by the sidecar)
│   ├── nginx-healthcheck.sh         # -> /usr/local/bin/           (active health check)
│   └── nginx-healthcheck.service    # -> /etc/systemd/system/
├── nodes/
│   ├── backend.conf                 # -> /etc/nginx/conf.d/        (identical on both nodes)
│   ├── node1-index.html             # -> /usr/share/nginx/html/devops/index.html on node1
│   └── node2-index.html             # -> /usr/share/nginx/html/devops/index.html on node2
└── Screenshots/                     # evidence from my run
```

---

## Quick start

Give the three VMs the addresses above, then clone this repo on **each** VM and run the matching role. **Build the nodes first.**

```bash
git clone https://github.com/SushantDhungel/nginx-load-balancer.git
cd nginx-load-balancer
chmod +x setup.sh
```

```bash
./setup.sh node1      # on node1
./setup.sh node2      # on node2
./setup.sh lb         # on the load balancer, last
```

Finally, add this line to the hosts file of your **host** machine (`/etc/hosts` on Linux/macOS, `C:\Windows\System32\drivers\etc\hosts` on Windows, as administrator):

```
192.168.100.164   lb.test
```

The `lb` role refuses to continue if a node doesn't answer `/health`. The TLS certificate is generated on the load balancer and is never stored in this repo.

---

## Step-by-step walkthrough

The sections below show what `setup.sh` automates, with the evidence from my run.

### 1. Set the hostnames

```bash
sudo hostnamectl set-hostname node1          # on node1
sudo hostnamectl set-hostname loadbalancer   # on the load balancer
sudo hostnamectl set-hostname node2          # on node2
exec bash
```

| node1 | load balancer | node2 |
|---|---|---|
| ![node1 hostname](Screenshots/01-node1-set-hostname.png) | ![load balancer hostname](Screenshots/02-loadbalancer-set-hostname.png) | ![node2 hostname](Screenshots/03-node2-set-hostname.png) |

### 2. Build the backend nodes (node1 and node2)

Install and start Nginx:

```bash
sudo dnf install nginx -y
sudo systemctl enable --now nginx
sudo systemctl status nginx --no-pager
```

| node1 | node2 |
|---|---|
| ![node1 nginx running](Screenshots/05-node1-nginx-running.png) | ![node2 nginx running](Screenshots/04-node2-nginx-running.png) |

Open port 80 **only to the load balancer**. The nodes have no reason to answer anyone else:

```bash
sudo firewall-cmd --permanent --add-rich-rule='rule family="ipv4" source address="192.168.100.164" port port="80" protocol="tcp" accept'
sudo firewall-cmd --reload
sudo firewall-cmd --list-all
```

| node1 | node2 |
|---|---|
| ![node1 firewall](Screenshots/07-node1-firewall-rich-rule.png) | ![node2 firewall](Screenshots/06-node2-firewall-rich-rule.png) |

Give each node a page that names itself, plus the server block (identical on both nodes):

```bash
sudo mkdir -p /usr/share/nginx/html/devops
sudo vim /usr/share/nginx/html/devops/index.html     # nodes/node1-index.html or nodes/node2-index.html
sudo vim /etc/nginx/conf.d/backend.conf              # nodes/backend.conf
```

| node1 | node2 |
|---|---|
| ![node1 page and config](Screenshots/08-node1-create-page-and-backend-conf.png) | ![node2 page and config](Screenshots/09-node2-create-page-and-backend-conf.png) |

Test the config and reload. `nginx -t` succeeds on both nodes (it prints a warning about `server_name "_"`, see [Things worth knowing](#things-worth-knowing-from-my-run)):

```bash
sudo nginx -t
sudo systemctl reload nginx
```

| node1 | node2 |
|---|---|
| ![node1 nginx -t](Screenshots/11-node1-nginx-test-and-reload.png) | ![node2 nginx -t](Screenshots/10-node2-nginx-test-and-reload.png) |

### 3. Prove each node before the load balancer exists

Run these **from the load balancer machine**. It is the only host the nodes' firewall answers. If either fails, stop, because nothing downstream will work.

```bash
curl -s http://192.168.100.162/health
curl -s http://192.168.100.162/ | grep "Served by"
curl -s http://192.168.100.163/health
curl -s http://192.168.100.163/ | grep "Served by"
```

| node1 (192.168.100.162) | node2 (192.168.100.163) |
|---|---|
| ![node1 check](Screenshots/12-lb-checks-node1-health-and-page.png) | ![node2 check](Screenshots/13-lb-checks-node2-health-and-page.png) |

### 4. Load balancer: Nginx, firewall, SELinux, TLS

```bash
sudo dnf install nginx -y
sudo systemctl enable --now nginx
sudo systemctl status nginx --no-pager
```

![load balancer nginx running](Screenshots/14-lb-nginx-running.png)

The load balancer is the only machine the outside world reaches, so it gets the public ports. Port 80 stays open only to redirect to 443:

```bash
sudo firewall-cmd --permanent --add-service=http
sudo firewall-cmd --permanent --add-service=https
sudo firewall-cmd --reload
sudo firewall-cmd --list-all
```

![load balancer firewall](Screenshots/15-lb-firewall-http-https.png)

**SELinux.** On RHEL-family systems it blocks Nginx from opening outbound connections by default. Skipping this is the most common cause of `502 Bad Gateway` on an otherwise correct config:

```bash
getenforce
sudo setsebool -P httpd_can_network_connect 1
getsebool httpd_can_network_connect
```

![SELinux](Screenshots/16-lb-selinux-boolean.png)

**TLS certificate.** TLS terminates at the edge, and the nodes keep speaking plain HTTP on their firewalled network. A self-signed certificate is right for a lab:

```bash
sudo mkdir -p /etc/nginx/tls
sudo openssl req -x509 -nodes -days 365 -newkey rsa:2048 \
  -keyout /etc/nginx/tls/lb.key -out /etc/nginx/tls/lb.crt \
  -subj "/C=US/ST=State/L=City/O=Lab/CN=lb.test"
sudo chmod 600 /etc/nginx/tls/lb.key
```

![TLS certificate](Screenshots/17-lb-self-signed-certificate.png)

The browser shows a certificate warning, which is expected because no public CA vouches for a self-signed certificate. On the command line use `curl -k`. The private key lives only on the load balancer, which is why `*.key` is in `.gitignore`.

### 5. Load balancer configuration

```bash
sudo vim /etc/nginx/conf.d/upstream.conf        # loadbalancer/upstream.conf
sudo vim /etc/nginx/conf.d/loadbalancer.conf    # loadbalancer/loadbalancer.conf
sudo nginx -t
sudo systemctl reload nginx
```

Use `reload`, not `restart`: a reload lets old workers finish their requests, while a restart drops every open connection on the one machine all clients talk to.

![LB config test](Screenshots/18-lb-config-test-and-reload.png)

### 6. Active health checks (sidecar)

Open-source Nginx only has *passive* health checks: a node is found to be sick when a real request to it fails. Active checks (`health_check`) are an Nginx Plus feature. The open-source answer is a **sidecar**: a small script that probes each node's `/health` every 5 seconds, rewrites `upstream.conf` marking sick nodes `down`, and reloads Nginx only when the pool actually changed.

```bash
sudo vim /usr/local/bin/nginx-healthcheck.sh       # loadbalancer/nginx-healthcheck.sh
sudo chmod +x /usr/local/bin/nginx-healthcheck.sh
sudo vim /etc/systemd/system/nginx-healthcheck.service   # loadbalancer/nginx-healthcheck.service
sudo systemctl daemon-reload
sudo systemctl enable --now nginx-healthcheck
journalctl -u nginx-healthcheck -f
```

![Sidecar setup](Screenshots/19-lb-healthcheck-service-setup.png)

The journal shows the sidecar working. It logs only when something changes. Here it marked `192.168.100.163` (node2) as DOWN right after starting, then the pool changed again a few seconds later:

![Sidecar journal](Screenshots/20-lb-healthcheck-journal-pool-changes.png)

### 7. Name resolution on the host

On the host machine, map the load balancer's name:

```
192.168.100.164   lb.test
```

### 8. Tests

**Nginx's own connection counters**, from the load balancer (allowed by the `allow` rules in `loadbalancer.conf`):

```bash
curl -sk https://192.168.100.164/nginx_status
```

![nginx_status](Screenshots/21-lb-nginx-status.png)

**From the host.** The health endpoint is answered by Nginx itself over plain HTTP and says nothing about the backends:

```bash
curl -s http://lb.test/lb-health
```

![lb-health](Screenshots/22-host-lb-health.png)

**HTTP redirects to HTTPS** (`301 Moved Permanently`), and **HTTPS is served over HTTP/2** (`HTTP/2 200`):

```bash
curl -sI http://lb.test/ | head -3
curl -skI https://lb.test/ | head -5
```

| HTTP → 301 | HTTPS → HTTP/2 200 |
|---|---|
| ![301 redirect](Screenshots/23-host-http-301-redirect.png) | ![HTTPS](Screenshots/24-host-https-200-http2.png) |

**Request distribution.** Use `curl`, not the browser. Browsers cache and hold keepalive connections, which can pin you to one node and make round robin look broken when it is not:

```bash
for i in $(seq 1 10); do curl -sk https://lb.test/ | grep -o "node[12]"; done | sort | uniq -c
```

![Distribution test](Screenshots/25-host-distribution-test-10-requests.png)

The output is `10 node1` and `10 node2` for 10 requests because each page contains the node name **twice** (in the `<title>` and in the "Served by" line), so `grep -o` prints two matches per request. That means **5 requests went to each node**, an even split.

**The routing decision in the load balancer's log.** Each line shows the client, the chosen upstream, and timings. The upstream strictly alternates between `.163` and `.162`:

```bash
sudo tail -f /var/log/nginx/lb_access.log
```

![LB access log](Screenshots/26-lb-access-log-alternating-upstreams.png)

**In the browser** at `https://lb.test/` (after accepting the self-signed warning) the page alternates between node1 (red `01`) and node2 (green `02`):

| node1 | node2 |
|---|---|
| ![browser node1](Screenshots/27-host-browser-node1.png) | ![browser node2](Screenshots/28-host-browser-node2.png) |

**The other end of the same requests** is each node's own log. The client in every line is `192.168.100.164`, the load balancer, never the host `192.168.100.32`:

```bash
sudo tail -f /var/log/nginx/backend_access.log
```

| node1 | node2 |
|---|---|
| ![node1 log](Screenshots/29-node1-access-log-peer-is-lb.png) | ![node2 log](Screenshots/30-node2-access-log-peer-is-lb.png) |

### 9. Failover test

**Stop Nginx on node1:**

```bash
sudo systemctl stop nginx
```

![node1 stopped](Screenshots/31-node1-stop-nginx.png)

**The sidecar notices.** It probes every 5 seconds and logs that `192.168.100.162` is unreachable and marked DOWN:

```bash
journalctl -u nginx-healthcheck -n 5 --no-pager
```

![Sidecar sees node1 down](Screenshots/32-lb-healthcheck-journal-node1-down.png)

**The client sees nothing.** 20 requests produce 40 matches (two per page), and **all 40 are `node2`**. No request failed:

```bash
for i in $(seq 1 20); do curl -sk https://lb.test/ | grep -o "node[12]"; done | sort | uniq -c
```

![Failover test](Screenshots/33-host-failover-test-all-node2.png)

Two layers protect the client. The **passive layer** (`max_fails` and `proxy_next_upstream`) retries a refused request on the other node before the client sees an error. The **active layer** (the sidecar) then removes the dead node from the pool. They complement each other, which is why the config keeps both.

**Bring node1 back.** There is no command to run on the load balancer. The sidecar probes node1, writes it back into the pool, and reloads:

```bash
sudo systemctl start nginx
sleep 6
```

![node1 started](Screenshots/34-node1-start-nginx.png)

```bash
for i in $(seq 1 6); do curl -sk https://lb.test/ | grep -o "node[12]"; done
```

Both nodes are serving again. Each request prints its node twice (`node1 node1 node2 node2 ...`), alternating:

![Recovery test](Screenshots/35-host-recovery-test-both-nodes.png)

**Honest limitations:**
- If **every** node fails, the generated pool is all `down` and Nginx answers `502` with `no live upstreams` in the error log. That is correct behavior: a load balancer should refuse honestly.
- The sidecar **owns `upstream.conf`**. A hand edit is overwritten within 5 seconds.
- Five seconds is the detection ceiling. Inside that window the passive checks still cover you.
- Retries apply to idempotent requests. `GET` and `HEAD` are retried on the next upstream; `POST` is not unless you add `non_idempotent` to `proxy_next_upstream`, because retrying a payment submission is how you charge someone twice.

### 10. Changing the load balancing method

The method is the first line inside `upstream`. Remember that the sidecar owns `upstream.conf`: either stop it (`sudo systemctl stop nginx-healthcheck`) and edit the file by hand, or set `METHOD` in `/usr/local/bin/nginx-healthcheck.sh` and restart the sidecar. Then run `nginx -t`, reload, and re-run the 10-request counter from step 8 to watch the numbers move.

![Changing the method](Screenshots/36-lb-change-method-test-and-reload.png)

The snippets below show only the lines that matter. In this repo the real upstream is named `backend_servers`, and it also keeps `zone` and `keepalive`.

**Round Robin**

The default, no directive. Sequential rotation. Right for uniform, stateless nodes:

```nginx
upstream backend_servers {
    server 192.168.100.162:80;
    server 192.168.100.163:80;
}
```

**Least Connections**

Sends each request to the node holding the fewest. Right when request durations vary: uploads, reports, long polls:

```nginx
upstream backend_servers {
    least_conn;
    server 192.168.100.162:80;
    server 192.168.100.163:80;
}
```

**Weighted**

A share per node, combines with any method. Right when the machines are not the same size:

```nginx
upstream backend_servers {
    server 192.168.100.162:80 weight=3;    # ~60% of traffic
    server 192.168.100.163:80 weight=2;    # ~40%
}
```

**IP hash**

Pins a client to a node so in-memory sessions survive. For IPv4 the key is the first three octets, so a whole /24 lands on one node, which is why an office behind one NAT becomes one node's problem:

```nginx
upstream backend_servers {
    ip_hash;
    server 192.168.100.162:80;
    server 192.168.100.163:80;
}
```

**Generic hash**

Route on any variable. `$request_uri` gives cache affinity (each node caches a distinct slice), and `consistent` limits how many keys reshuffle when a node joins or leaves:

```nginx
upstream backend_servers {
    hash $request_uri consistent;
    server 192.168.100.162:80;
    server 192.168.100.163:80;
}
```

**Random with two choices**

Available since 1.15.1. Picks two at random, then the emptier of the two. Right for large pools, or when several load balancers front one pool and a shared `least_conn` view would herd:

```nginx
upstream backend_servers {
    random two least_conn;
    server 192.168.100.162:80;
    server 192.168.100.163:80;
}
```

---

## How the configuration works

**`upstream.conf`** (the pool, written by the sidecar):

| Directive | Purpose |
|---|---|
| `upstream backend_servers { ... }` | Names the pool that `proxy_pass` points to |
| `zone backend 64k` | Shares the pool's state across worker processes, so a dead node is discovered once, not once per worker |
| `max_fails=3 fail_timeout=30s` | Three failures within 30 s take a node out for 30 s, then it is probed again |
| `keepalive 32` | Keeps idle connections to the nodes for reuse |
| `server ... down` | Written by the sidecar for a node that failed its health probe |

**`loadbalancer.conf`:**

| Piece | Purpose |
|---|---|
| `log_format upstreamlog` | Adds `$upstream_addr` so every log line names the node that answered |
| Port 80 server | Serves `/lb-health` itself and redirects everything else to HTTPS with a `301` |
| Port 443 server | TLS termination (TLS 1.2 and 1.3), HTTP/2, and basic security headers |
| `proxy_set_header Host / X-Real-IP / X-Forwarded-For / X-Forwarded-Proto` | Passes the original request context to the nodes |
| `proxy_http_version 1.1` and `Connection ""` | Required for keepalive to the nodes |
| `proxy_next_upstream error timeout http_502 http_503 http_504` | Retries a failed request on the other node, so one dead node is invisible to the client |
| `location = /nginx_status` | Connection counters, restricted to the lab network and the host |
| `location ~ /\.` | Denies access to hidden files |

**`nodes/backend.conf`** uses `server_name _;` so it matches any `Host` header. The load balancer forwards `Host $host`, so requests reach the nodes carrying `lb.test`, not the node's own address. A server block named after the node's IP would never match.

---

## Things worth knowing from my run

- **Counts are doubled in the `grep -o` tests.** Each node's page contains its name twice, so a result such as `10 node1` means 5 requests. The access log (screenshot 26) confirms the strict alternation.
- **A typo in my first systemd unit.** In screenshot 19 I wrote `WantedBy=muti-user.target`, and systemd warned that the unit was *added as a dependency to a non-existent unit*. The service started with `--now`, but it was not wired into the real boot target. The correct spelling is `multi-user.target`, and the unit file in this repo uses it. After fixing a unit run `sudo systemctl daemon-reload` and `sudo systemctl reenable nginx-healthcheck`.
- **`nginx -t` warns about `server_name "_"` on both nodes** (screenshots 10 and 11). The test still succeeds and the pages are served correctly. The warning means two server blocks both claim the name `_`. Commenting out the stock `server { ... }` block in `/etc/nginx/nginx.conf` removes it, and `setup.sh` does that.

## Troubleshooting

| Symptom | Likely cause | Check |
|---|---|---|
| `502 Bad Gateway` on every request | SELinux boolean not set on the load balancer | `getsebool httpd_can_network_connect` |
| `502` with `no live upstreams` in the error log | Every node was marked `down` by the sidecar | `cat /etc/nginx/conf.d/upstream.conf`, then check the nodes and their firewalls |
| `502` or timeout from one node only | Rich rule missing or wrong source IP on that node | `sudo firewall-cmd --list-all` on the node |
| `nginx -t`: `duplicate default server` | Stock `server {}` still active in `nginx.conf` | Comment it out and re-test |
| `nginx -t`: `host not found in upstream "backend_servers"` | `upstream.conf` missing or renamed | It must exist in `conf.d/` before reloading |
| Browser warning or `curl` SSL error | Self-signed certificate, expected | Accept it in the browser, use `curl -k` |
| Browser shows the same node on every reload | Browser cache or keepalive, not a config fault | Use the `curl` loop |
| A hand edit to `upstream.conf` disappears | The sidecar owns that file | Stop the sidecar, or change `METHOD` in the script |

## Useful commands

```bash
sudo nginx -t                                   # always test before reload
sudo systemctl reload nginx                     # apply changes without dropping connections
sudo tail -f /var/log/nginx/lb_access.log       # LB: client -> chosen upstream
sudo tail -f /var/log/nginx/lb_error.log        # LB: connect() failed, no live upstreams
sudo tail -f /var/log/nginx/backend_access.log  # node: requests arriving from the LB
journalctl -u nginx-healthcheck -f              # LB: health check decisions
grep 192.168.100 /etc/nginx/conf.d/upstream.conf  # LB: which nodes are up or down
```

## Clean up

```bash
# Load balancer
sudo systemctl disable --now nginx-healthcheck
sudo rm /etc/systemd/system/nginx-healthcheck.service /usr/local/bin/nginx-healthcheck.sh
sudo rm /etc/nginx/conf.d/loadbalancer.conf /etc/nginx/conf.d/upstream.conf
sudo rm -r /etc/nginx/tls
sudo systemctl reload nginx

# Each node
sudo rm /etc/nginx/conf.d/backend.conf
sudo rm -r /usr/share/nginx/html/devops
sudo systemctl reload nginx
```

## What I learned

- A load balancer is a reverse proxy with more than one backend. The client sees one address, and the pool behind it can change.
- A custom log format with `$upstream_addr` makes the routing decision visible. The load balancer's log and a node's log show both ends of the same request.
- Failover needs two layers: passive retries protect the very next request, and an active health check keeps the pool accurate.
- TLS can terminate at the edge while the nodes stay on a firewalled plain-HTTP network.
- Test distribution with `curl`, not a browser, and read the numbers carefully. A doubled count can mean a doubled match, not a doubled request.

## Next steps

- Try each method from step 10 and compare the 10-request counts
- Put a second load balancer in front of the pool for high availability
- Replace the self-signed certificate with one from Let's Encrypt on a public domain

## Credits

Based on Lab 5.1.B (Nginx as a Static Site, Reverse Proxy, and Load Balancing) from https://github.com/techgeek68/DevOps
