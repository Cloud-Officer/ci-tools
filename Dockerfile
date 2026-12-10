# Use Ubuntu 26.04 as the base image
FROM ubuntu:26.04

# Labels
LABEL org.opencontainers.image.source=https://github.com/Cloud-Officer/ci-tools
LABEL org.opencontainers.image.description="This is a collection of tools to run locally or on a CI pipeline."
LABEL org.opencontainers.image.licenses=MIT

# Set the environment variable to noninteractive to avoid prompts during package installation
ENV DEBIAN_FRONTEND=noninteractive
ENV LANG=C.UTF-8 LC_ALL=C.UTF-8

# Update and install dependencies
RUN \
	apt-get update && \
	apt-get install --no-install-recommends --yes \
		autoconf \
		autogen \
		automake \
		build-essential \
		ca-certificates \
		clang \
		curl \
		file \
		gcc \
		git \
		git-lfs \
		gnupg \
		golang \
		intltool \
		jq \
		libtool \
		libtool-bin \
		make \
		pipx \
		pkg-config \
		ruby \
		ruby-all-dev \
		ruby-build \
		ruby-bundler \
		ruby-dev \
		ssh \
		sudo \
		unzip \
		wget \
		zip \
		&& \
	rm -rf /var/lib/apt/lists/*

# Install AWS dependencies
WORKDIR /tmp
COPY aws-cli-pgp-key.asc /tmp/aws-cli-pgp-key.asc
RUN \
	ssm_arch="$(test "$(uname -m)" = "x86_64" && echo "64bit" || echo "arm64")" && \
# install AWS CLI, verifying the signature against the AWS CLI Team key \
	curl -fsSL "https://awscli.amazonaws.com/awscli-exe-linux-$(uname -m).zip" -o "awscliv2.zip" && \
	curl -fsSL "https://awscli.amazonaws.com/awscli-exe-linux-$(uname -m).zip.sig" -o "awscliv2.sig" && \
	gpg --batch --import /tmp/aws-cli-pgp-key.asc && \
	gpg --batch --verify awscliv2.sig awscliv2.zip && \
	unzip awscliv2.zip && \
	./aws/install && \
# download AWS CLI SSM plugin \
	curl -fsSL "https://s3.amazonaws.com/session-manager-downloads/plugin/latest/ubuntu_${ssm_arch}/session-manager-plugin.deb" -o "session-manager-plugin.deb" && \
# patch buggy AWS package (inject shebangs in shell scripts, fix permissions, fix missing file) \
	dpkg-deb --raw-extract session-manager-plugin.deb tmp-deb && \
	sed -i '1i #!/bin/sh' tmp-deb/DEBIAN/preinst && \
	sed -i '1i #!/bin/sh' tmp-deb/DEBIAN/postinst && \
	sed -i '1i #!/bin/sh' tmp-deb/DEBIAN/prerm && \
	sed -i '1i #!/bin/sh' tmp-deb/DEBIAN/postrm && \
	chmod 0755 tmp-deb/DEBIAN/pre* tmp-deb/DEBIAN/post* && \
	touch tmp-deb/usr/local/sessionmanagerplugin/seelog.xml && \
# install patched package \
	dpkg-deb --build tmp-deb session-manager-plugin.patched.deb && \
	dpkg -i session-manager-plugin.patched.deb && \
	rm -rf ./aws/ awscliv2.zip awscliv2.sig /tmp/aws-cli-pgp-key.asc session-manager-plugin*deb

# Add user/group citools and add ubuntu user to that group. The uid/gid are
# pinned so the numeric USER below cannot drift: ubuntu:26.04 already ships an
# `ubuntu` user at 1000, so an unpinned useradd lands on 1001 today, but that is
# a property of the base image's account list rather than a guarantee.
RUN groupadd -g 1001 citools && useradd -m -u 1001 -g 1001 -s /bin/bash citools && echo 'citools ALL=(ALL) NOPASSWD:ALL' >>/etc/sudoers && adduser ubuntu citools

# Copy the checked-out source (build context is the tagged commit; .git excluded via .dockerignore)
COPY . /home/citools/ci-tools

# Install ci-tools dependencies and create a symlink. Numeric uid (DL3066).
USER 0
WORKDIR /home/citools/ci-tools
RUN chown -R citools:citools . && bundle install && ln -s "/home/citools/ci-tools/brew-resources.rb" "/usr/local/bin/brew-resources" && ln -s "/home/citools/ci-tools/cycle-keys.rb" "/usr/local/bin/cycle-keys" && ln -s "/home/citools/ci-tools/deploy.rb" "/usr/local/bin/deploy" && ln -s "/home/citools/ci-tools/encrypt-logs.rb" "/usr/local/bin/encrypt-logs" && ln -s "/home/citools/ci-tools/generate-codeowners" "/usr/local/bin/generate-codeowners" && ln -s "/home/citools/ci-tools/linters" "/usr/local/bin/linters" && ln -s "/home/citools/ci-tools/ssm-jump" "/usr/local/bin/ssm-jump"

# Healthcheck. JSON notation with an explicit shell (DL3025): the `||` makes
# this a shell expression, and naming /bin/sh is what the bare form did anyway.
HEALTHCHECK --interval=30s --timeout=5s --start-period=5s --retries=3 CMD ["/bin/sh", "-c", "pgrep -x sleep || exit 1"]

# Entrypoint. Numeric uid (DL3066): a name resolves only against this image's
# /etc/passwd, so a host or orchestrator matching by uid cannot resolve
# `citools`. 1001 is the uid created above.
USER 1001
CMD ["bash", "-c", "sleep 86400"]
