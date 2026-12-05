#!/usr/bin/env bash
# Sets up ONE machine of the three-VM Nginx load balancer lab (Fedora / RHEL family).
#
#   node1          192.168.100.162   ->  ./setup.sh node1
#   node2          192.168.100.163   ->  ./setup.sh node2
#   loadbalancer   192.168.100.164   ->  ./setup.sh lb
#
# Run it from the repo folder as a normal user with sudo rights.
# Build node1 and node2 FIRST, then the load balancer.
#
# Not done by this script: IP addresses (see README, "Machines").
set -euo pipefail
cd "$(dirname "$0")"

LB_IP="192.168.100.164"
NODE1_IP="192.168.100.162"
NODE2_IP="192.168.100.163"

usage() {
    echo "Usage: $0 {node1|node2|lb}"
    echo "  node1   backend node 1 ($NODE1_IP)"
    echo "  node2   backend node 2 ($NODE2_IP)"
    echo "  lb      load balancer  ($LB_IP)   (run last)"
    exit 1
}

# The stock server block in nginx.conf claims "listen 80 default_server", which
# clashes with our own server blocks. Comment it out (backup kept once).
disable_stock_server() {
    local conf=/etc/nginx/nginx.conf tmp
    if ! sudo grep -qE '^[[:space:]]+server[[:space:]]*\{' "$conf"; then
        echo "    stock server block already commented out"
        return
    fi
    echo "    commenting out the stock server block (backup: $conf.orig-lab)"
    sudo cp -n "$conf" "$conf.orig-lab"
    tmp="$(mktemp)"
    awk '
        !active && /^[[:space:]]+server[[:space:]]*\{[[:space:]]*$/ { active = 1; depth = 0 }
        active {
            line = $0
            depth += gsub(/\{/, "{", line) - gsub(/\}/, "}", line)
            print "#" $0
            if (depth <= 0) active = 0
            next
        }
        { print }
    ' "$conf" > "$tmp"
    sudo cp "$tmp" "$conf"        # overwrite in place so the SELinux label is kept
    rm -f "$tmp"
}

# ---------------------------------------------------------------- nodes ---
setup_node() {
    local n=$1
    echo "==> [node$n] Hostname"
    sudo hostnamectl set-hostname "node$n"

    echo "==> [node$n] Installing Nginx"
    sudo dnf install -y nginx

    echo "==> [node$n] Disabling the stock server block"
    disable_stock_server

    echo "==> [node$n] Installing the page and the server block"
    sudo mkdir -p /usr/share/nginx/html/devops
    sudo install -m 0644 "nodes/node${n}-index.html" /usr/share/nginx/html/devops/index.html
    sudo install -m 0644 nodes/backend.conf /etc/nginx/conf.d/backend.conf
    if command -v restorecon > /dev/null 2>&1; then
        sudo restorecon -R /usr/share/nginx/html/devops
    fi
    sudo nginx -t

    echo "==> [node$n] Starting Nginx"
    sudo systemctl enable --now nginx
    sudo systemctl reload nginx

    echo "==> [node$n] Firewall: only the load balancer ($LB_IP) may reach port 80"
    local rule="rule family=\"ipv4\" source address=\"$LB_IP\" port port=\"80\" protocol=\"tcp\" accept"
    if ! sudo firewall-cmd --permanent --query-rich-rule="$rule" > /dev/null; then
        sudo firewall-cmd --permanent --add-rich-rule="$rule"
    fi
    sudo firewall-cmd --reload
    sudo firewall-cmd --list-all

    echo
    echo "node$n ready. From the load balancer, test it with:"
    echo "  curl -s http://$(node_ip "$n")/health"
    echo "  curl -s http://$(node_ip "$n")/ | grep 'Served by'"
}

node_ip() { if [ "$1" = "1" ]; then echo "$NODE1_IP"; else echo "$NODE2_IP"; fi; }

# ------------------------------------------------------- load balancer ---
setup_lb() {
    echo "==> [lb] Checking that both nodes answer (they must exist first)"
    for ip in "$NODE1_IP" "$NODE2_IP"; do
        if ! curl -sf --max-time 3 "http://$ip/health" > /dev/null; then
            echo "ERROR: $ip does not answer /health. Build the nodes first." >&2
            exit 1
        fi
        echo "    $ip healthy"
    done

    echo "==> [lb] Hostname"
    sudo hostnamectl set-hostname loadbalancer

    echo "==> [lb] Installing Nginx and OpenSSL"
    sudo dnf install -y nginx openssl

    echo "==> [lb] Firewall: open HTTP and HTTPS"
    sudo firewall-cmd --permanent --add-service=http
    sudo firewall-cmd --permanent --add-service=https
    sudo firewall-cmd --reload

    echo "==> [lb] SELinux: allow Nginx to open upstream connections"
    if command -v setsebool > /dev/null 2>&1; then
        sudo setsebool -P httpd_can_network_connect 1
        getsebool httpd_can_network_connect
    fi

    echo "==> [lb] Self-signed TLS certificate (kept on this machine only)"
    if [ ! -f /etc/nginx/tls/lb.crt ]; then
        sudo mkdir -p /etc/nginx/tls
        sudo openssl req -x509 -nodes -days 365 -newkey rsa:2048 \
            -keyout /etc/nginx/tls/lb.key -out /etc/nginx/tls/lb.crt \
            -subj "/C=US/ST=State/L=City/O=Lab/CN=lb.test"
        sudo chmod 600 /etc/nginx/tls/lb.key
    else
        echo "    certificate already exists, keeping it"
    fi

    echo "==> [lb] Disabling the stock server block"
    disable_stock_server

    echo "==> [lb] Installing the Nginx configuration"
    sudo install -m 0644 loadbalancer/upstream.conf     /etc/nginx/conf.d/upstream.conf
    sudo install -m 0644 loadbalancer/loadbalancer.conf /etc/nginx/conf.d/loadbalancer.conf
    sudo nginx -t

    echo "==> [lb] Starting Nginx"
    sudo systemctl enable --now nginx
    sudo systemctl reload nginx

    echo "==> [lb] Installing the health check sidecar"
    sudo install -m 0755 loadbalancer/nginx-healthcheck.sh      /usr/local/bin/nginx-healthcheck.sh
    sudo install -m 0644 loadbalancer/nginx-healthcheck.service /etc/systemd/system/nginx-healthcheck.service
    if command -v restorecon > /dev/null 2>&1; then
        sudo restorecon /usr/local/bin/nginx-healthcheck.sh /etc/systemd/system/nginx-healthcheck.service
    fi
    sudo systemctl daemon-reload
    sudo systemctl enable --now nginx-healthcheck
    sudo systemctl status nginx-healthcheck --no-pager || true

    echo
    echo "Load balancer ready. Next:"
    echo "  - on your HOST machine add to its hosts file:   $LB_IP   lb.test"
    echo "  - then:  curl -s http://lb.test/lb-health"
    echo "           for i in \$(seq 1 10); do curl -sk https://lb.test/ | grep -o 'node[12]'; done | sort | uniq -c"
}

case "${1:-}" in
    node1) setup_node 1 ;;
    node2) setup_node 2 ;;
    lb)    setup_lb ;;
    *)     usage ;;
esac
