FROM nginx:alpine

# adduser leaves the password field as !, which sshd reads as a locked account and refuses even for a key.
RUN apk add --no-cache openssh-server iptables tini \
    && adduser -D -s /sbin/nologin jump \
    && echo 'jump:*' | chpasswd -e

COPY nginx/nginx.conf /etc/nginx/nginx.conf
COPY nginx/routes.conf /etc/nginx/routes.conf
COPY sshd_config /etc/ssh/sshd_config
COPY entrypoint.sh /usr/local/bin/router-entrypoint

ENTRYPOINT ["/sbin/tini", "--", "/bin/sh", "/usr/local/bin/router-entrypoint"]
# Setting ENTRYPOINT clears the CMD inherited from nginx:alpine.
CMD ["nginx", "-g", "daemon off;"]
