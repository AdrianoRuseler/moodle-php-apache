ARG PHP_VERSION
FROM php:${PHP_VERSION}-apache-trixie

# Optional: If you need the variable AFTER the FROM (inside the build), 
# you must redeclare it:
ARG PHP_VERSION
RUN echo "Building with PHP version: ${PHP_VERSION}"

# So we can use it anywhere for conditional stuff. Keeping BC with old (non-buildkit, builders)
ARG TARGETPLATFORM
ENV TARGETPLATFORM=${TARGETPLATFORM:-linux/amd64}
RUN echo "Building for ${TARGETPLATFORM}"

# Install some packages that are useful within the images.
RUN apt-get update && apt-get install -y \
    bc default-mysql-client-core git locales wget \
    && rm -rf /var/lib/apt/lists/*

# 1. Set an environment variable for easier updates
ENV TZ=America/Sao_Paulo

# 2. Configure the OS timezone
# We use 'noninteractive' to prevent tzdata from prompting for input
RUN ln -snf /usr/share/zoneinfo/$TZ /etc/localtime && echo $TZ > /etc/timezone

# 3. Configure PHP's timezone
# This creates a custom .ini file to override the default setting
RUN echo "date.timezone = $TZ" > /usr/local/etc/php/conf.d/docker-php-ext-timezone.ini

# Verify the settings
RUN php -r "echo 'PHP Timezone: ' . date_default_timezone_get() . PHP_EOL;"

# 2. Configure and generate locales
RUN sed -i -e 's/# en_AU.UTF-8 UTF-8/en_AU.UTF-8 UTF-8/' /etc/locale.gen && \
    sed -i -e 's/# en_US.UTF-8 UTF-8/en_US.UTF-8 UTF-8/' /etc/locale.gen && \
    sed -i -e 's/# pt_BR.UTF-8 UTF-8/pt_BR.UTF-8 UTF-8/' /etc/locale.gen && \
    locale-gen

# 3. Set environment variables so PHP/Moodle recognize the locale
ENV LANG=en_US.UTF-8
ENV LC_ALL=en_US.UTF-8

# Setup the required extensions.
ADD root/tmp/setup/php-extensions.sh /tmp/setup/php-extensions.sh
RUN /tmp/setup/php-extensions.sh

# Copy the Composer binary from the official Composer image
#COPY --from=composer:latest /usr/bin/composer /usr/bin/composer

RUN mkdir /var/www/moodledata && chown www-data /var/www/moodledata && \
    mkdir /var/www/phpunitdata && chown www-data /var/www/phpunitdata && \
    mkdir /var/www/behatdata && chown www-data /var/www/behatdata && \
    mkdir /var/www/behatfaildumps && chown www-data /var/www/behatfaildumps && \
    mkdir /var/www/.npm && chown www-data /var/www/.npm && \
    mkdir /var/www/.nvm && chown www-data /var/www/.nvm

ADD root/usr /usr
ADD root/etc /etc
ADD root/system-docker-entrypoint.d/wwwroot.sh /system-docker-entrypoint.d/10-wwwroot.sh

# Moodle helper scripts -> available as commands on the PATH:
#   moodle-init-git, moodle-init-release, moodle-update, moodle-logdb
COPY scripts/init-plugins-git.sh     /usr/local/bin/moodle-init-git
COPY scripts/init-plugins-release.sh /usr/local/bin/moodle-init-release
COPY scripts/moodle-update.sh        /usr/local/bin/moodle-update
COPY scripts/moodle-logdb.sh         /usr/local/bin/moodle-logdb
# Strip Windows line endings (CRLF breaks "#!/bin/sh") and make executable
RUN for f in moodle-init-git moodle-init-release moodle-update moodle-logdb; do \
        sed -i 's/\r$//' /usr/local/bin/$f && chmod 0755 /usr/local/bin/$f; \
    done

# Fix the original permissions of /tmp, the PHP default upload tmp dir.
RUN chmod 777 /tmp && chmod +t /tmp

# Keep our image size down..
RUN apt-get autoremove -y
RUN apt-get clean
RUN rm -rf /var/lib/apt/lists/*

# Allow configuration of the Apache DocumentRoot via environment variable.
# Note: Do not specify a default value here, as it will be set in the
#       `wwwroot.sh` script, which will be run before the Apache server starts.
#       This allows the user to override the default value by setting the
#       `APACHE_DOCUMENT_ROOT` environment variable when running the container.

RUN sed -ri -e 's!/var/www/html!${APACHE_DOCUMENT_ROOT}!g' /etc/apache2/sites-available/*.conf
RUN sed -ri -e 's!/var/www/!${APACHE_DOCUMENT_ROOT}!g' /etc/apache2/apache2.conf /etc/apache2/conf-available/*.conf

CMD ["apache2-foreground"]
ENTRYPOINT ["moodle-docker-php-entrypoint"]
