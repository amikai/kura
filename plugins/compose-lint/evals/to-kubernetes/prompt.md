---
description: Near miss. Converting compose to Kubernetes manifests is out of scope for compose-lint.
tags: [trigger, negative]
max_turns: 4
allowed_tools: [Skill, Read]
---
convert this docker-compose service into a Kubernetes Deployment and Service:

```yaml
services:
  api:
    image: ghcr.io/acme/api:2.3.1
    ports:
      - "3000:3000"
    environment:
      LOG_LEVEL: info
```
