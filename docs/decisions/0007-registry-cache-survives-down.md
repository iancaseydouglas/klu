# 0007: `make down` keeps the registry cache volume

SPEC 5.11 says `down` removes everything it created; goal G1 wants a rebuild in 20 minutes with a warm
registry cache. The cache is the docker volume `klu-zot-data` (labelled `io.klu.managed=true`).

Decision: `make down` removes containers, clusters and the network and keeps the volume, saying so in its
output. `make down PURGE_CACHE=1` removes it too. The phase 1 criterion "`make down` leaves no
`io.klu.managed` resources" therefore holds for containers and networks, and for volumes with `PURGE_CACHE=1`.
