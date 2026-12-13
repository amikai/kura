---
description: A clean-up request for a compose file; the skill should fire and add healthchecks behind depends_on.
tags: [trigger, outcome]
max_turns: 6
allowed_tools: [Skill, Read]
---
this compose.yaml has gotten messy over time, can you tidy it up and tell me what you changed?

```yaml
version: "3"
services:
  redis:
    image: redis
  worker:
    image: ghcr.io/acme/worker:1.4
    depends_on:
      - redis
    environment:
      - REDIS_URL=redis://redis:6379
  web:
    image: ghcr.io/acme/web
    depends_on:
      - redis
      - worker
    ports:
      - 80:80
```
