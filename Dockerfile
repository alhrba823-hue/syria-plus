FROM node:22-alpine
WORKDIR /app
COPY server.js index.html ./
ENV PORT=3000 DB_FILE=/data/syriaplus.db TRUST_PROXY=1
VOLUME ["/data"]
EXPOSE 3000
CMD ["node", "--disable-warning=ExperimentalWarning", "server.js"]
