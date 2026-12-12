# Generic HTTP/Microservice Benchmark Plugin

This plugin serves as the universal testing profile for any standard HTTP/1.1, HTTP/2, or HTTP/3 service (Go, Rust, Java, Python, Node.js, C++).

## Integration in CI/CD via REST API

Other microservice repositories can invoke `zlbench` directly in their CI pipelines:

```bash
# Blocking CI execution: returns HTTP 200 on SLA pass, HTTP 412 on SLA regression
curl -s -f -X POST http://zlbench-server:8091/api/v1/benchmark \
  -H "Content-Type: application/json" \
  -d '{
    "project": "user-service",
    "target_url": "http://10.0.1.25:8080/health",
    "scenario": "adaptive",
    "concurrency": 1000,
    "duration_s": 10,
    "sla": {
      "max_p99_ms": 20.0,
      "min_qps": 50000.0,
      "max_error_rate": 0.01
    }
  }'
```
