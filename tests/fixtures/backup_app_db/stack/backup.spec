# managed-by: makeshack
schema	1
remote	offsite
include_rclone_conf	true
schedule	03:30
randomized_delay	10m
persistent	true
service	api	api	ghcr.io/example/api:1.0
service	db	db	docker.io/library/postgres:17-alpine
caddy_image	docker.io/library/caddy:2-alpine
volume	caddydata	caddydata
exclude_volume	dbdata	database:main
env_file	%h/.config/stack/db.env
stack_file	Caddyfile
unit	api.container
unit	appnet.network
unit	caddy.container
unit	caddydata.volume
unit	db.container
unit	dbdata.volume
db_postgres	main	db	api	api_prod	POSTGRES_PASSWORD	30
healthcheck	https://api.example.com/healthz	false	200	30	api
