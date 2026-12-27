# managed-by: makeshack
schema	1
remote	b2-prod
include_rclone_conf	false
schedule	*-*-* 02:15:00
randomized_delay	30m
persistent	false
service	api	api-svc	localhost/api:local
service	blog	blog	localhost/blog:local
service	db	pg-main	docker.io/library/postgres:17-alpine
service	worker	worker	localhost/worker:dev
caddy_image	docker.io/library/caddy:2-alpine
volume	caddydata	caddydata
volume	media	media
exclude_volume	cache	explicit
exclude_volume	dbdata	database:pg
env_file	%h/.config/stack/api.env
env_file	%h/.config/stack/db.env
env_file	%h/.config/stack/shared.env
stack_file	Caddyfile
path	%h/.config/stack/api-config
path	%h/.config/stack/site
path	%h/.local/share/notes
path	/etc/letsencrypt/custom
unit	api.container
unit	api.network
unit	blog.container
unit	blog.network
unit	cache.volume
unit	caddy.container
unit	caddydata.volume
unit	db.container
unit	dbdata.volume
unit	media.volume
unit	worker.container
image_local	api	api	localhost/api:local	file	%h/.config/stack/images/api.tar
image_local	blog	blog	localhost/blog:local	save	-
image_local	worker	worker	localhost/worker:dev	skip	-
db_cmd_meta	custom	blog	45
db_cmd_dump	custom	sh
db_cmd_dump	custom	-c
db_cmd_dump	custom	tar -cf - /var/lib/blog/media
db_cmd_restore	custom	tar
db_cmd_restore	custom	-xf
db_cmd_restore	custom	-
db_cmd_restore	custom	-C
db_cmd_restore	custom	/
db_cmd_ready	custom	test
db_cmd_ready	custom	-d
db_cmd_ready	custom	/var/lib/blog/media
db_postgres	pg	pg-main	appuser	appdb	PG_PASS	60
healthcheck	https://example.com/	false	200	30	-
healthcheck	https://api.example.com/ready	false	204	15	api
