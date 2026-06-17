FROM node:22-alpine AS deps
WORKDIR /app
COPY package.json ./
RUN npm install --omit=dev=false --no-audit --no-fund

FROM node:22-alpine AS runtime
WORKDIR /app
ENV NODE_ENV=production NODE_OPTIONS=--enable-source-maps
COPY --from=deps /app/node_modules ./node_modules
COPY package.json tsconfig.json ./
COPY src ./src
COPY cmd ./cmd
USER node
EXPOSE 8080
# tsx runs TS directly so source uses extensionless imports without a build step.
ENTRYPOINT ["node", "--import", "tsx/esm", "cmd/api/main.ts"]
