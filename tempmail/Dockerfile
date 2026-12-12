# No dependencies to install: the service is plain Node.
FROM node:22-alpine
WORKDIR /app
COPY package.json ./
COPY bin ./bin
COPY src ./src
ENV HOST=0.0.0.0 PORT=8787 NODE_ENV=production
EXPOSE 8787
USER node
ENTRYPOINT ["node", "bin/keel-tempmail.js"]
CMD ["serve"]
