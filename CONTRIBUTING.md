# Contributing to the HiPay Fullservice module for Magento 2.0

> :warning: This repository is a mirror of a private repository for this plugin, so we are not able to merge your PRs directly in GitHub. Any open PRs will be added to the main repository and closed in GitHub. Any contributor will be credited in the plugin's changelog.

Contributions to the HiPay Fullservice module for Magento 2.0 should be made via GitHub [pull requests][pull-requests] and discussed using GitHub [issues][issues].

## Contributing

### Before you start

If you would like to make a significant change, please open an issue to discuss it, in order to minimize duplication of effort.

### Install

Installation with Docker for testing

If you are a developer or a QA developer, you can use this project with Docker and Docker Compose.
Requirements for your environment:

- Git (<https://git-scm.com/>)
- Docker (<https://docs.docker.com/engine/installation/>)
- Docker Compose (<https://docs.docker.com/compose/>)

Here is the procedure to be applied to a Linux environment:

Open a terminal and select the folder of your choice.

Clone the HiPay Enterprise Magento2 project in your environment with Git:

```sh
git clone https://github.com/hipay/hipay-fullservice-sdk-magento2.git
```

1. Copy the content from the file `bin/docker/conf/development/auth.env.sample` and paste it in `bin/docker/conf/development/auth.env` file. Then, fill it with your personal tokens.
2. Copy the content from the file `bin/docker/conf/development/auth.json.sample` and paste it in `bin/docker/conf/development/auth.json` file. Then, fill it with your personal magento credentials.
3. Copy the content from the file `bin/docker/conf/development/hipay.env.sample` and paste it in `bin/docker/conf/development/hipay.env` file. Then, fill it with your personal vars.
4. Copy the content from the files `bin/docker/conf/development/mage.env.sample` and `bin/docker/conf/development/module.env.sample` then paste it in `bin/docker/conf/development/mage.env` and `bin/docker/conf/development/module.env` files.

Go in the project root folder and enter this command:

```sh
./magento.sh init
```

Your container is loading: wait for a few seconds while Docker installs Magento2 and the HiPay module.*

You can now test the HiPay Enterprise module in a browser with this URL: <http://localhost:8096>

To connect to the back office, go to this URL: <http://localhost:8096/admin>

The login and password are demo / hipay123.
You can test the module with your account configuration.

### Daily commands

| Command | Effect |
| --- | --- |
| `./magento.sh init` | Full reset: drops the containers, their volumes and the Magento sources, then rebuilds and reinstalls everything. |
| `./magento.sh restart` | Restarts the existing containers. Does **not** rebuild the image. |
| `./magento.sh build` | Rebuilds the `phpfpm` image, then recreates the container with fresh anonymous volumes. Use it after any change to `bin/docker/images/default/Dockerfile` or `entrypoint.sh`: the image inherits `VOLUME /var/www`, so a stale anonymous volume keeps masking what the new image writes there. |
| `./magento.sh kill` | Stops everything and removes the volumes and the Magento sources. |

### Debug

If you want to debug locally our CMS module, here are the steps :

- Verify the value of `XDEBUG_CONFIG.client_host` in your `hipay.env` file you have copied in last step.
  - For Linux users, it should be `172.17.0.1` (value by default)
  - For MacOS users, replace it by `host.docker.internal`
- Then, create a Xdebug launch according to your IDE (here is for VSCode) :

  ```json
  {
    "name": "Magento2",
    "type": "php",
    "request": "launch",
    "hostname": "172.17.0.1", // Only for Linux users
    "port": 9003,
    "pathMappings": {
        "/var/www/html/app/code/HiPay/FullserviceMagento/Api": "${workspaceFolder}/Api",
        "/var/www/html/app/code/HiPay/FullserviceMagento/Block": "${workspaceFolder}/Block",
        "/var/www/html/app/code/HiPay/FullserviceMagento/Controller": "${workspaceFolder}/Controller",
        "/var/www/html/app/code/HiPay/FullserviceMagento/etc": "${workspaceFolder}/etc",
        "/var/www/html/app/code/HiPay/FullserviceMagento/Helper": "${workspaceFolder}/Helper",
        "/var/www/html/app/code/HiPay/FullserviceMagento/Model": "${workspaceFolder}/Model",
        "/var/www/html/app/code/HiPay/FullserviceMagento/Console": "${workspaceFolder}/Console",
        "/var/www/html/app/code/HiPay/FullserviceMagento/Observer": "${workspaceFolder}/Observer",
        "/var/www/html/app/code/HiPay/FullserviceMagento/Plugin": "${workspaceFolder}/Plugin",
        "/var/www/html/app/code/HiPay/FullserviceMagento/Ui": "${workspaceFolder}/Ui",
        "/var/www/html/app/code/HiPay/FullserviceMagento/view": "${workspaceFolder}/view",
        "/var/www/html/app/code/HiPay/FullserviceMagento/Setup": "${workspaceFolder}/Setup",
        "/var/www/html/app/code/HiPay/FullserviceMagento/Cron": "${workspaceFolder}/Cron",
        "/var/www/html/app/code/HiPay/FullserviceMagento/i18n": "${workspaceFolder}/i18n",
        "/var/www/html/app/code/HiPay/FullserviceMagento/Logger": "${workspaceFolder}/Logger",
        "/var/www/html/app/code/HiPay/FullserviceMagento/Test": "${workspaceFolder}/Test",
        "/var/www/html/app/code/HiPay/FullserviceMagento/composer.json": "${workspaceFolder}/composer.json",
        "/var/www/html/app/code/HiPay/FullserviceMagento/registration.php": "${workspaceFolder}/registration.php",
        "/var/www/html/tests": "${workspaceFolder}/tests",
        "/var/www/html/var/log": "${workspaceFolder}/log",
        "/var/www/html/sdk": "${workspaceFolder}/conf/sdk",
        "/var/www/html": "${workspaceFolder}/web"
    }
  }
  ```

### Making the request

Development takes place against the `develop` branch of this repository and pull requests should be opened against that branch.

### Testing

Any contributions should pass all tests.

## Licensing

The HiPay Fullservice module for Magento 2.0 is released under an [Apache 2.0][project-license] license. Any code you submit will be released under that license.

[project-license]: LICENSE.md

[pull-requests]: https://github.com/hipay/hipay-fullservice-sdk-magento2/pulls
[issues]: https://github.com/hipay/hipay-fullservice-sdk-magento2/issues
