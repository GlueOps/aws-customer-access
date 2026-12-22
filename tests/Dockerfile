FROM amazon/aws-cli:2.31.0@sha256:3b018ce74732c98acf6f1de59b3a89587cb7f9eb6ea0d1447d1779091b2bf057
RUN dnf install -y -q jq && dnf clean all
ENTRYPOINT ["bash"]
WORKDIR /repo
COPY setup-role.sh ./
COPY tests ./tests
