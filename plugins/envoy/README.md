# Envoy Proxy Performance Benchmark Profile

This plugin provides optimized Envoy configuration guidelines and verification hooks for high-throughput benchmarking.

## Key Envoy Optimization Flags (`envoy.yaml`)

```yaml
static_resources:
  listeners:
  - name: listener_0
    address:
      socket_address: { address: 0.0.0.0, port_value: 8080 }
    filter_chains:
    - filters:
      - name: envoy.filters.network.http_connection_manager
        typed_config:
          "@type": type.googleapis.com/envoy.extensions.filters.network.http_connection_manager.v3.HttpConnectionManager
          stat_prefix: ingress_http
          codec_type: AUTO
          stream_idle_timeout: 0s
          delayed_close_timeout: 0s
          max_requests_per_connection: 1000000
          route_config:
            name: local_route
            virtual_hosts:
            - name: local_service
              domains: ["*"]
              routes:
              - match: { prefix: "/" }
                direct_response: { status: 200, body: { inline_string: "OK" } }
```

## Running zlbench against Envoy

```bash
# HTTP/2 High Stream Concurrency
zlbench run --h2 -c 1000 -s 50 http://<envoy-ip>:8080/

# Stepped Gradient Capacity Test
zlbench ladder -g 2000,5000,10000,20000 http://<envoy-ip>:8080/
```
