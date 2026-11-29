;; -*- mode: eask; lexical-binding: t -*-

(package "limen"
         "0.1.0"
         "Emacs interface for agents")

(website-url "https://github.com/srnnkls/limen")
(license "GPL-3.0-or-later")

(keywords "tools" "processes")

(package-file "limen.el")

(source 'gnu)
(source 'nongnu)
(source 'melpa)

(depends-on "emacs" "29.1")
(depends-on "transient" "0.9.0")
(depends-on "magit-section" "4.0.0")

(load-paths ".")

(files "limen*.el" "bin/limen" "license"
       '("extensions/limen-hooks"
         "extensions/limen-hooks/index.ts"
         "extensions/limen-hooks/runtime.mjs")
       '("extensions/limen-mcp"
         "extensions/limen-mcp/index.ts"
         "extensions/limen-mcp/runtime.mjs")
       '(:exclude "limen*-tests.el"))

(defconst limen-test-file-spec
  '("limen*-tests.el")
  "File spec for ERT suites excluded from the package files.")

(load (expand-file-name ".loqui/elisp/strict.el"
                        (file-name-directory load-file-name))
      nil t)

(script "test" (loqui-eask-command "eask test ert" limen-test-file-spec))

(script "test-extensions"
        "node --test extensions/limen-hooks/runtime.test.mjs extensions/limen-mcp/runtime.test.mjs")
