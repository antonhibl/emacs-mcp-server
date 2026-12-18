;;; test-mcp-transport-tcp.el --- TCP Transport Tests for MCP Server -*- lexical-binding: t; -*-

;;; Commentary:
;; Unit and loopback integration tests for `mcp-server-transport-tcp'.

;;; Code:

(require 'ert)
(require 'json)
(require 'test-helpers)
(require 'mcp-server)
(require 'mcp-server-transport-tcp)

(defun mcp-test-tcp--wait-for-line (proc &optional timeout)
  "Wait up to TIMEOUT seconds for a newline-terminated line from PROC.
Processes network I/O for PROC and the server using `accept-process-output'."
  (let ((deadline (+ (float-time) (or timeout 5.0))))
    (while (and (not (string-match-p "\n" (or (process-get proc 'mcp-test-buf) "")))
                (< (float-time) deadline))
      (accept-process-output nil 0.05)
      (when (and proc (process-live-p proc))
        (accept-process-output proc 0.05)))
    (let ((buf (or (process-get proc 'mcp-test-buf) "")))
      (unless (string-match "\n" buf)
        (error "Timed out waiting for JSON-RPC response from TCP server (buf=%S)" buf))
      (let* ((nl (match-beginning 0))
             (line (substring buf 0 nl)))
        (process-put proc 'mcp-test-buf (substring buf (1+ nl)))
        (string-trim-right line "\r")))))

(ert-deftest mcp-test-tcp-transport-registered ()
  "TCP transport must be registered with a valid send-raw-fn."
  (let ((transport (mcp-server-transport-get "tcp")))
    (should (mcp-server-transport-p transport))
    (should (functionp (mcp-server-transport-start-fn transport)))
    (should (functionp (mcp-server-transport-stop-fn transport)))
    (should (functionp (mcp-server-transport-send-fn transport)))
    (should (functionp (mcp-server-transport-send-raw-fn transport)))
    (should (functionp (mcp-server-transport-status-fn transport)))
    (should (functionp (mcp-server-transport-list-clients-fn transport)))
    (should (functionp (mcp-server-transport-disconnect-client-fn transport)))))

(ert-deftest mcp-test-tcp-rejects-non-loopback-by-default ()
  "Starting TCP transport on 0.0.0.0 must error unless explicitly allowed."
  (let ((mcp-server-tcp-allow-non-loopback nil))
    (unwind-protect
        (should-error (mcp-server-start-tcp nil "0.0.0.0" 0) :type 'error)
      (when mcp-server-running
        (ignore-errors (mcp-server-stop))))))

(ert-deftest mcp-test-tcp-server-lifecycle-and-jsonrpc ()
  "Test full TCP server lifecycle, JSON-RPC round-trips, and client management."
  (let ((client nil)
        (mcp-server-security-allowed-dangerous-functions nil)
        (mcp-server-security-prompt-for-permissions nil))
    (unwind-protect
        (progn
          ;; Start TCP server on loopback with ephemeral port 0
          (mcp-server-start-tcp nil "127.0.0.1" 0)
          (should (eq mcp-server-running t))
          (should (equal mcp-server-current-transport "tcp"))
          (should (mcp-server--transport-alive-p))

          (let* ((status (mcp-server-transport-status "tcp"))
                 (port (alist-get 'port status))
                 (addr (mcp-server-transport-tcp-address)))
            (should (integerp port))
            (should (> port 0))
            (should (equal addr (format "127.0.0.1:%d" port)))

            ;; Connect an Emacs TCP client
            (setq client
                  (make-network-process
                   :name "mcp-test-tcp-client"
                   :family 'ipv4
                   :host "127.0.0.1"
                   :service port
                   :coding 'utf-8-unix
                   :noquery t
                   :filter (lambda (proc chunk)
                             (process-put
                              proc 'mcp-test-buf
                              (concat (or (process-get proc 'mcp-test-buf) "") chunk)))))
            (should (process-live-p client))

            ;; Give server sentinel a moment to register the new client
            (accept-process-output nil 0.05)

            ;; 1. Send initialize request
            (let ((init-req (mcp-test-make-jsonrpc-request
                             1 "initialize"
                             `((protocolVersion . "2024-11-05")
                               (capabilities . ,(make-hash-table :test 'equal))
                               (clientInfo . ((name . "ert-tcp-client")
                                              (version . "1.0.0")))))))
              (process-send-string client (concat (json-encode init-req) "\n"))
              (let* ((line (mcp-test-tcp--wait-for-line client))
                     (resp (json-parse-string line :object-type 'alist :array-type 'list)))
                (mcp-test-should-be-valid-jsonrpc resp)
                (should (equal (alist-get 'id resp) 1))
                (mcp-test-should-be-valid-mcp-initialize-result
                 (alist-get 'result resp))))

            ;; 2. Send tools/list request
            (let ((list-req (mcp-test-make-jsonrpc-request 2 "tools/list")))
              (process-send-string client (concat (json-encode list-req) "\n"))
              (let* ((line (mcp-test-tcp--wait-for-line client))
                     (resp (json-parse-string line :object-type 'alist :array-type 'list))
                     (tools (alist-get 'tools (alist-get 'result resp))))
                (mcp-test-should-be-valid-jsonrpc resp)
                (should (equal (alist-get 'id resp) 2))
                (should (listp tools))
                (should (> (length tools) 0))))

            ;; 3. Send tools/call (eval-elisp "(+ 1 2)") -> exercises send-raw-fn
            (let ((call-req (mcp-test-make-jsonrpc-request
                             3 "tools/call"
                             '((name . "eval-elisp")
                               (arguments . ((expression . "(+ 1 2)")))))))
              (process-send-string client (concat (json-encode call-req) "\n"))
              (let* ((line (mcp-test-tcp--wait-for-line client))
                     (resp (json-parse-string line :object-type 'alist :array-type 'list))
                     (result (alist-get 'result resp))
                     (content (alist-get 'content result)))
                (mcp-test-should-be-valid-jsonrpc resp)
                (should (equal (alist-get 'id resp) 3))
                (should (eq (alist-get 'isError result) :false))
                (should (listp content))
                (should (equal (alist-get 'text (car content)) "3"))))

            ;; 4. Verify client listing and disconnect
            (let ((clients (mcp-server-transport-list-clients "tcp")))
              (should (= (length clients) 1))
              (let ((client-id (alist-get 'id (car clients))))
                (should (stringp client-id))
                (should (mcp-server-transport-disconnect-client "tcp" client-id))
                (accept-process-output nil 0.05)
                (should (null (mcp-server-transport-list-clients "tcp")))))))

      ;; Always clean up client and server
      (when (and client (process-live-p client))
        (ignore-errors (delete-process client)))
      (when mcp-server-running
        (ignore-errors (mcp-server-stop))))

    ;; Verify stopped state
    (should-not mcp-server-running)
    (should-not mcp-server-current-transport)
    (should-not (mcp-server-transport-tcp-address))))

(provide 'test-mcp-transport-tcp)
;;; test-mcp-transport-tcp.el ends here
