FROM pgvector/pgvector:pg18@sha256:4ca949433a6a599383ad36180a0503062f6fbd3863ab5343e00309870436313f

ENV POSTGIS_VERSION=3.7.0+dfsg-3.pgdg13+1

RUN apt-get update \
  && apt-get install --no-install-recommends -y \
    "postgresql-18-postgis-3=${POSTGIS_VERSION}" \
    "postgresql-18-postgis-3-scripts=${POSTGIS_VERSION}" \
  && rm -rf /var/lib/apt/lists/*

COPY docker-entrypoint-initdb.d/10-validate-extensions.sh \
  /docker-entrypoint-initdb.d/10-validate-extensions.sh
