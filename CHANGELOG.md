# Changelog

## [2.0.0](https://github.com/GlueOps/aws-customer-access/compare/v1.0.1...v2.0.0) (2026-12-22)


### ⚠ BREAKING CHANGES

* running the script on an existing role now removes the trust that GlueOps' old access key uses. OpenTofu and kubectl stop working with that key straight away, so be ready to use the hub first. See "Migrate an account from access keys" in the README.

### Features

* remove the role's old trust in its own account ([#5](https://github.com/GlueOps/aws-customer-access/issues/5)) ([2bcbac3](https://github.com/GlueOps/aws-customer-access/commit/2bcbac3a5893153ec7603cbc0c3f8175ae468cb9))

## [1.0.1](https://github.com/GlueOps/aws-customer-access/compare/v1.0.0...v1.0.1) (2026-12-22)


### Miscellaneous Chores

* **deps:** update the test tools ([ffcfccf](https://github.com/GlueOps/aws-customer-access/commit/ffcfccf0a278fe9c96591df5b4002a472757827f))

## 1.0.0 (2026-12-22)


### Features

* add setup-role.sh to give GlueOps access through an IAM role ([17ef27d](https://github.com/GlueOps/aws-customer-access/commit/17ef27d8ee9787f410a0bf11fc75e4c0bc7633d0))
* add setup-role.sh to give GlueOps access through an IAM role ([d39357a](https://github.com/GlueOps/aws-customer-access/commit/d39357a7c5b739b87e03654b92fb301e7eec1783))
* back up IAM settings before changing them ([ead7d59](https://github.com/GlueOps/aws-customer-access/commit/ead7d593dff5295534b06a0e5014a4239a048654))
* generate the external ID when none is given ([048d90a](https://github.com/GlueOps/aws-customer-access/commit/048d90a3411b531de24f37cbf6a6fce6bc39fb56))


### Documentation

* publish the production hub account ID and use the standard release config ([686e39e](https://github.com/GlueOps/aws-customer-access/commit/686e39e1ab654346e5e8a8f9950a5b6cdaf09d5a))
