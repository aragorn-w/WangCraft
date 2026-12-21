# Wolf's Minecraft app: Games on Whales' Prism Launcher image (Fedora, Prism
# from its COPR, Java 21) plus Java 25, which Minecraft 26.x requires. Built by
# wolf-up.sh as wolf-prismlauncher:java25; Wolf uses a local image as it is.
FROM ghcr.io/games-on-whales/prismlauncher:fedora@sha256:c1167ab11bce08c877fc6beda67a9656c698b033488443e0fdbd681f28e399ad
RUN dnf --enablerepo=adoptium-temurin-java-repository install -y temurin-25-jdk \
    && dnf clean all
