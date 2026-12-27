FROM docker.io/kalilinux/kali-rolling:latest

LABEL org.kalighost.distro="kali" \
      org.kalighost.aur_helper="none"

ARG DEBIAN_FRONTEND=noninteractive
ARG USERNAME=user
ARG USER_SHELL=/bin/zsh
ARG USER_UID=1000
ARG USER_GID=1000

RUN apt-get update && \
    apt-get install -y --no-install-recommends \
      sudo \
      iproute2 \
      iputils-ping \
      dhcpcd-base \
      openvpn \
      curl \
      wget \
      ca-certificates \
      dnsutils \
      netcat-openbsd \
      zsh \
      bash \
      kitty \
      tmux \
      nano \
      git \
      python3 \
      python3-pip \
      fonts-dejavu-core \
      dbus-x11 \
      libgl1 \
      libglx0 \
      libegl1 \
      libgl1-mesa-dri \
      libglx-mesa0 && \
    apt-get clean && \
    rm -rf /var/lib/apt/lists/*

RUN set -eux; \
    if ! getent group "${USER_GID}" >/dev/null 2>&1; then \
        groupadd -g "${USER_GID}" "${USERNAME}"; \
    fi; \
    existing_user="$(getent passwd "${USER_UID}" | cut -d: -f1 || true)"; \
    if [ -n "${existing_user}" ] && [ "${existing_user}" != "${USERNAME}" ]; then \
        userdel -r "${existing_user}" 2>/dev/null || userdel "${existing_user}"; \
    fi; \
    useradd -m -u "${USER_UID}" -g "${USER_GID}" -s "${USER_SHELL}" "${USERNAME}"; \
    usermod -aG sudo "${USERNAME}"

ENV RUNTIME_USER="${USERNAME}" \
    RUNTIME_SHELL="${USER_SHELL}"

USER ${USERNAME}
WORKDIR /home/${USERNAME}

CMD ["sleep", "infinity"]
