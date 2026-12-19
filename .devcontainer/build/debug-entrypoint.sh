#!/usr/bin/env bash

cat << 'EOF'
━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
⚠️   WARNING: DEBUG MODE IS ENABLED
━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

Container status will show 'Up' but services are NOT running.
This is intentional for debugging purposes.

Important:
  - supervisord is NOT started automatically
  - code-server is NOT running
  - supervisord Web UI (port 4222) is NOT accessible

To start supervisord manually:
  supervisord -c /etc/supervisor/supervisord.conf

Note:
  supervisord -t is NOT a dry-run validation mode in this image.
  It still starts supervisord and only strips ANSI output.

To check supervisord status:
  supervisorctl status

To exit debug mode:
  1. Edit docker-compose.yml
  2. Set DEBUG_MODE=false
  3. Restart container: docker-compose restart

━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
EOF

echo ""
echo "Starting bash shell for debugging..."
echo ""

# Keep container running with bash
exec /bin/bash
