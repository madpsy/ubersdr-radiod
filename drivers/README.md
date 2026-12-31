# Drivers kept here

A front end driver radiod loads that is neither in upstream ka9q-radio nor fetched
from its own repository at build time.

**`web888.c`** (a Web-888 running [kiwi-offload](https://github.com/madpsy/kiwi-offload#web-888))
is a copy of kiwi-offload's `radiod/web888.c`, unchanged. It is copied, not fetched
at a commit as `hl2.c` is, because kiwi-offload keeps its history as one commit that
is replaced on every push: a commit pinned here would stop existing.

Change it there, then copy it here:

```sh
cp ../kiwi-offload/radiod/web888.c drivers/web888.c
```

The image records the copy it was built from, by its SHA-256, in
`/usr/local/share/ka9q-radio/EXTRA_DRIVERS`.
