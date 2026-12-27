# managed-by: makeshack
schema	1
remote	backups
include_rclone_conf	true
schedule	daily
randomized_delay	15m
persistent	true
caddy_image	docker.io/library/caddy:2-alpine
volume	caddydata	caddydata
stack_file	Caddyfile
path	%h/.config/stack/site
unit	caddy.container
unit	caddydata.volume
unit	web.network
healthcheck	https://localhost:8443/	true	200	30	caddy
