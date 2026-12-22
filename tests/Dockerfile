FROM amazon/aws-cli:2.44.5@sha256:ac9e777bb646806860458cb4f10d89301e3208f3c0e8d44dc20fc47af12d0835
RUN dnf install -y -q jq && dnf clean all
ENTRYPOINT ["bash"]
WORKDIR /repo
COPY setup-role.sh ./
COPY tests ./tests
