---
description: A compose file pasted for a pre-deploy check, without the word "lint"; the skill should fire and flag log rotation, which a plain answer rarely mentions.
tags: [trigger, outcome]
max_turns: 6
allowed_tools: [Skill, Read]
---
can you sanity check this before I deploy it?

```yaml
services:
  db:
    image: postgres:latest
    environment:
      POSTGRES_PASSWORD: hunter2
  app:
    image: myorg/app
    depends_on: [db]
    ports:
      - "8080:8080"
```
