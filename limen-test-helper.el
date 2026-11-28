;;; limen-test-helper.el --- Shared setup of Limen's ERT suites -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Sören Nikolaus

;; Author: Sören Nikolaus <soeren@code17.io>
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Every suite that toggles a subscribing mode loads this, so the Emacs
;; running the tests owns a private runtime root instead of the user's.

;;; Code:

(defvar limen-hooks-runtime-directory)

(let ((root (file-name-as-directory (make-temp-file "limen-test-runtime" t))))
  (setq limen-hooks-runtime-directory root)
  (add-hook 'kill-emacs-hook (lambda () (delete-directory root t))))

(provide 'limen-test-helper)
;;; limen-test-helper.el ends here
