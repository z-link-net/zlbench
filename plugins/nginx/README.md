# Nginx Performance Benchmark Profile

This plugin provides optimized configuration templates and lifecycle hooks for benchmarking **Nginx** (Reverse Proxy & Web Server).

## Recommended Nginx Tuning for Benchmarks (`nginx.conf`)

```nginx
user nginx;
worker_processes auto;
worker_cpu_affinity auto;
worker_rlimit_nofile 1048576;

events {
    worker_connections 65536;
    use epoll;
    multi_accept on;
}

http {
    access_log off;
    sendfile on;
    tcp_nopush on;
    tcp_nodelay on;
    keepalive_timeout 65s;
    keepalive_requests 100000;

    server {
        listen 8080 reuseport default_server;
        location / {
            return 200 "OK\n";
            add_header Content-Type text/plain;
        }
    }
}
```

## Running zlbench against Nginx

```bash
# Standard 10k Concurrency
zlbench run -c 10000 -d 30s http://<nginx-ip>:8080/

# Autonomous Capacity Knee-Point Detection
zlbench adaptive --init-concurrency 500 --sla-p99 15ms http://<nginx-ip>:8080/
```
