#!/bin/sh

if [ $# -ne 1 ]; then
  echo "Usage: $0 <platform>"
  echo "docker or podman"
  exit 1
fi

platform=$1

cat << EOF > "$HOME/tmp/nginx-full.conf"
events {}

http {
$(cat nginx/nginx.conf)
}
EOF

sudo chmod 0755 /etc/cni

if command -v nginx; then
  sudo cp -v "$HOME/tmp/nginx-full.conf" /etc/nginx/nginx.conf
  sudo cp -v ./certs/proxy.crt /etc/ssl/certs/
  sudo cp -v ./certs/proxy.key /etc/ssl/private/
  sudo systemctl disable nginx
  sudo systemctl restart nginx
  sudo nginx -t
else
  if [ "$platform" = "podman" ]; then
    podman stop nginx-reverse-proxy
    podman rm -f nginx-reverse-proxy
    podman-compose -f nginx/docker-compose.yml build
    podman-compose -f nginx/docker-compose.yml up -d
  elif [ "$platform" = "docker" ]; then
    # sudo systemctl stop nginx
    docker stop nginx-reverse-proxy
    docker rm nginx-reverse-proxy -f
    docker rmi nginx-reverse-proxy
    echo docker exec -it --user root nginx-reverse-proxy /bin/bash
    echo docker exec -it --user root nginx-reverse-proxy tail -f /var/log/nginx/ddwrt-access.log
    echo docker logs nginx-reverse-proxy

    if command -v docker-compose; then
      docker compose -f nginx/docker-compose.yml build
      docker compose -f nginx/docker-compose.yml up -d
    else
      docker build -f nginx/Dockerfile -t nginx-reverse-proxy .
      docker run --name=nginx-reverse-proxy -h nginx-reverse-proxy -h nginx-reverse-proxy --restart always -p 443:443 -d nginx-reverse-proxy
    fi
  fi
fi

exit 0
