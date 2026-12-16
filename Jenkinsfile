def hostWorkspace = ''
pipeline {
    agent any

    options {
        buildDiscarder(logRotator(numToKeepStr: '15', artifactNumToKeepStr: '5'))
        disableConcurrentBuilds()
        timeout(time: 30, unit: 'MINUTES')
        skipDefaultCheckout(false)
    }

    // Showcase port: weekly run of main only (other branches get no timer). PR builds are switched off in
    // the multibranch job's UI settings, so Jenkins doesn't compete for the single homelab runner.
    triggers {
        cron(env.BRANCH_NAME == 'main' ? 'H 6 * * 0' : '')
    }

    // Jenkins UI parameters for quality gates, artifact promotion, and controlled SIL deployment strategy
    parameters {
        // =========================================================================
        // 1. QUALITY GATES & VERIFICATION (V&V AUDIT GATES)
        // =========================================================================
        booleanParam(
            name: 'ENABLE_BUILD_AND_TEST',
            defaultValue: true,
            description: 'Compile .NET solution, enforce zero warnings, execute TRX test suite, and run SonarQube SAST'
        )
        booleanParam(
            name: 'ENABLE_TRIVY_SCAN',
            defaultValue: true,
            description: 'Execute Trivy container vulnerability scan (Hard gate: breaks pipeline on HIGH or CRITICAL CVEs)'
        )
        booleanParam(
            name: 'ENABLE_INGRESS_HEALTH_CHECK',
            defaultValue: true,
            description: 'Verify service ingress readiness on port 8085 and trigger automated rollback ladder on failure'
        )

        // =========================================================================
        // 2. ARTIFACT PACKAGING & REGISTRY PROMOTION
        // =========================================================================
        booleanParam(
            name: 'ENABLE_RAW_RELEASE_PUBLISH',
            defaultValue: true,
            description: 'Package framework-dependent binary archive (.tar.gz) and SHA-256 digest to Nexus raw-hosted'
        )
        booleanParam(
            name: 'ENABLE_CONTAINER_PUBLISH',
            defaultValue: true,
            description: 'Build and push multi-architecture (amd64/arm64) Ubuntu Chiseled OCI image to Nexus registry'
        )

        // =========================================================================
        // 3. CONTROLLED SIL DEPLOYMENT STRATEGY
        // =========================================================================
        choice(
            name: 'DEPLOY_STRATEGY',
            choices: ['ANSIBLE', 'STANDALONE_SSH', 'SKIP'],
            description: 'Orchestration mechanism for targeting the physical SIL hardware node'
        )

        // =========================================================================
        // 4. INFRASTRUCTURE TOPOLOGY & AUDIT ENDPOINTS
        // =========================================================================
        string(
            name: 'DEPLOY_TARGET_HOST',
            defaultValue: 'sil-target.homelab.local',
            description: 'Physical IP or FQDN of the target SIL node (e.g., sil-target.homelab.local)'
        )
        string(
            name: 'INGRESS_PORT',
            defaultValue: '8085',
            description: 'Unprivileged NGINX reverse-proxy ingress listener port on target SIL node (e.g., 8085)'
        )
        string(
            name: 'SONAR_HOST_URL',
            defaultValue: 'http://nexus.homelab.local:9000',
            description: 'Internal SonarQube static code analysis server endpoint'
        )
        string(
            name: 'NEXUS_RAW_HOST_URL',
            defaultValue: 'http://nexus.homelab.local:8081/repository/raw-hosted',
            description: 'Internal Nexus raw release artifacts base URL'
        )
        string(
            name: 'JIRA_ISSUE_API_ENDPOINT',
            defaultValue: 'https://cp4learning.atlassian.net/rest/api/2/issue',
            description: 'Jira Cloud REST API base endpoint for bidirectional traceability updates'
        )
        string(
            name: 'HEALTH_CHECK_ENDPOINT',
            defaultValue: "/health",
            description: 'Health check endpoint path for ingress verification (e.g., /health or /api/health)'
        )
        string(
            name: 'PROMOTION_TIMEOUT_MINUTES',
            defaultValue: '60',
            description: 'V&V Approval timeout window in minutes (Homelab testing: use 2; Formal Release: use 60-120)'
        )
    }

    environment {
        // -------------------------------------------------------------------------
        // A. .NET SDK & MSBUILD COMPILATION IMMUTABILITY
        // -------------------------------------------------------------------------
        DOTNET_CLI_TELEMETRY_OPTOUT       = '1'
        DOTNET_SKIP_FIRST_TIME_EXPERIENCE = '1'
        DOTNET_NOLOGO                     = 'true'
        NUGET_XMLDOC_MODE                 = 'skip'
        ContinuousIntegrationBuild        = 'true'

        // -------------------------------------------------------------------------
        // B. ARTIFACT STAGING & REGISTRY COORDINATES
        // -------------------------------------------------------------------------
        REGISTRY_HOST                     = 'nexus.homelab.local:8082'
        IMAGE_NAME                        = 'mission-control/sensor-gateway'
        NEXUS_RAW_BASE                    = "${params.NEXUS_RAW_HOST_URL ?: 'http://nexus.homelab.local:8081/repository/raw-hosted'}"
        DOTNET_BUILDER_IMAGE              = 'nexus.homelab.local:8082/infrastructure/dotnet-builder:10.0-jdk21-sonar9.0.1-r2'
        SONAR_HOST_URL                    = "${params.SONAR_HOST_URL ?: 'http://nexus.homelab.local:9000'}"
        SONAR_PROJECT_KEY                 = 'mission-control-api'
        JIRA_API_URL                      = "${params.JIRA_ISSUE_API_ENDPOINT ?: 'https://cp4learning.atlassian.net/rest/api/2/issue'}"

        // -------------------------------------------------------------------------
        // C. SIL HARDWARE TARGET & DYNAMIC ROUTING
        // -------------------------------------------------------------------------
        DEPLOY_SIL_AGENT_NAME             = 'sil-agent-01'
        DEPLOY_HOST_USER                  = 'deployer'
        DEPLOY_HOST_IP                    = "${params.DEPLOY_TARGET_HOST ?: 'sil-target.homelab.local'}"
        DEPLOY_HOST_SSH                   = "${env.DEPLOY_HOST_USER}@${env.DEPLOY_HOST_IP}"
        HEALTH_CHECK_URL                  = "http://${env.DEPLOY_HOST_IP}:${params.INGRESS_PORT ?: '8085'}${params.HEALTH_CHECK_ENDPOINT ?: '/health'}"
    }

    stages {
        stage('Stage 1: Configuration Audit & Traceability Gate') {
            steps {
                script {
                    // 1. Establish Canonical Branch & Git Metadata
                    env.GIT_COMMIT_SHORT = sh(script: "git rev-parse --short HEAD", returnStdout: true).trim()
                    env.CURRENT_BRANCH   = env.CHANGE_BRANCH ?: env.BRANCH_NAME ?: sh(script: "git rev-parse --abbrev-ref HEAD", returnStdout: true).trim()
                    env.TARGET_RELEASE_TAG = "${BUILD_NUMBER}-${env.GIT_COMMIT_SHORT}"

                    // Docker-out-of-Docker: every `docker -v` needs the workspace path as the HOST sees it.
                    def jenkinsHomeHost = sh(
                        script: "docker inspect jenkins-controller --format '{{ range .Mounts }}{{ if eq .Destination \"/var/jenkins_home\" }}{{ .Source }}{{ end }}{{ end }}'",
                        returnStdout: true
                    ).trim()
                    hostWorkspace = WORKSPACE.replace('/var/jenkins_home', jenkinsHomeHost)

                    // 2. Path-Filtering: Check if changes strictly affect documentation
                    def changedFiles = sh(
                        script: 'git diff --name-only HEAD~1 HEAD 2>/dev/null || true',
                        returnStdout: true
                    ).trim().split('\n').findAll { it.trim() }

                    def docExtensions  = ['.md', '.txt', '.pdf', '.docx', '.rst', '.adoc']
                    def docDirectories = ['docs/', 'documentation/', 'wiki/']

                    boolean hasCodeChanges = changedFiles.any { filePath ->
                        boolean isDocExt = docExtensions.any { ext -> filePath.toLowerCase().endsWith(ext) }
                        boolean isDocDir = docDirectories.any { dir -> filePath.toLowerCase().startsWith(dir) }
                        return !(isDocExt || isDocDir)
                    }

                    if (!hasCodeChanges && changedFiles.size() > 0) {
                        currentBuild.description = "Skipped: Documentation changes only (*.md)"
                        currentBuild.result = 'NOT_BUILT'
                        error("DOCS_ONLY_SKIP: Commit strictly touches documentation. Terminating pipeline.")
                    }

                    // 3. Jira Audit Gate: Verify Issue Key in PR or Commits
                    def prSourceBranch = env.CHANGE_BRANCH ?: ""
                    def prTitle        = env.CHANGE_TITLE ?: ""
                    def commitLogs     = sh(script: "git log -5 --pretty=%B", returnStdout: true).trim()

                    def searchString = "${env.CURRENT_BRANCH} ${prSourceBranch} ${prTitle}\n${commitLogs}"
                    def jiraMatcher  = searchString =~ /(?i)([A-Z]{2,10}-\d+)/

                    if (!jiraMatcher) {
                        error("CONFIGURATION AUDIT FAILURE: No Jira issue key found. Controlled Goods and IEEE 828 standards mandate an active tracking ticket.")
                    }

                    env.JIRA_ID = jiraMatcher[0][1].toUpperCase()
                    currentBuild.displayName = "#${BUILD_NUMBER} [${env.JIRA_ID}]"
                    currentBuild.description = "SHA: ${env.GIT_COMMIT_SHORT} | Branch: ${env.CURRENT_BRANCH}"

                    echo "=========================================================="
                    echo "Traceability Audit Gate: PASSED"
                    echo "Jira Work Item:     ${env.JIRA_ID}"
                    echo "Commit SHA:         ${env.GIT_COMMIT_SHORT}"
                    echo "Release Tag:        ${env.TARGET_RELEASE_TAG}"
                    echo "Canonical Branch:   ${env.CURRENT_BRANCH}"
                    echo "Target SIL Node:    ${env.DEPLOY_SIL_AGENT_NAME} (${env.DEPLOY_HOST_IP})"
                    echo "=========================================================="
                }
            }
        }

        stage('Stage 2: .NET 10 Restore, Build, Test & SonarQube SAST') {
            when {
                beforeAgent true
                expression { params.ENABLE_BUILD_AND_TEST == true }
            }
            steps {
                script {
                    withCredentials([
                        string(credentialsId: 'sonar-token', variable: 'SONAR_TOKEN'),
                        string(credentialsId: 'nuget-source-url', variable: 'NUGET_SOURCE_URL'),
                        string(credentialsId: 'homelab-dns-flags', variable: 'HOMELAB_DNS_FLAGS'),
                        usernamePassword(credentialsId: 'nexus-docker-creds', usernameVariable: 'NEXUS_USER', passwordVariable: 'NEXUS_PASS')
                    ]) {
                        // Single quotes: the shell expands the secrets, Groovy never interpolates them.
                        // DooD: docker -v needs the HOST path of the workspace, not the controller path.
                        withEnv(["HOST_WORKSPACE=${hostWorkspace}"]) {
                            sh 'DOCKER_NET_FLAGS="$HOMELAB_DNS_FLAGS" ci/scripts/build-and-test.sh   # all logic shared by every CI tool'
                        }
                    }
                }
            }
            post {
                always {
                    junit allowEmptyResults: true, testResults: 'TestResults/*.trx'
                    archiveArtifacts allowEmptyArchive: true, artifacts: 'TestResults/*.trx'
                }
            }
        }

        stage('Stage 3: Publish Raw Binary Release Archive to Nexus') {
            when {
                beforeAgent true
                allOf {
                    expression { params.ENABLE_RAW_RELEASE_PUBLISH == true }
                    expression { return env.CURRENT_BRANCH in ['main', 'master'] }
                }
            }
            steps {
                withCredentials([usernamePassword(credentialsId: 'nexus-docker-creds', usernameVariable: 'NEXUS_USER', passwordVariable: 'NEXUS_PASS')]) {
                    sh 'CI_TOOL=jenkins ci/scripts/publish-raw.sh   # all logic shared by every CI tool'
                }
            }
        }

        stage('Stage 4: Container Security Gate & Multi-Arch Publish') {
            when {
                beforeAgent true
                expression { params.ENABLE_CONTAINER_PUBLISH == true }
            }
            steps {
                withCredentials([
                    usernamePassword(credentialsId: 'nexus-docker-creds', usernameVariable: 'NEXUS_USER', passwordVariable: 'NEXUS_PASS'),
                    string(credentialsId: 'nuget-source-url', variable: 'NUGET_SOURCE_URL')
                ]) {
                    withEnv([
                        "HOST_WORKSPACE=${hostWorkspace}",           // DooD: host path for docker -v
                        "GIT_COMMIT=${env.GIT_COMMIT_SHORT}",
                        "TRIVY_SCAN=${params.ENABLE_TRIVY_SCAN}",
                        "PUBLISH=${env.CURRENT_BRANCH in ['main', 'master']}",
                        'BUILDER_NAME=jenkins-ci-builder'
                    ]) {
                        sh 'ci/scripts/container-build-publish.sh   # all logic shared by every CI tool'
                        // No Jenkins signer yet: promote after the scan only, flagged in the log.
                        sh '''
                            set -euo pipefail
                            if [ "$PUBLISH" = "true" ]; then
                              . ./image.env
                              ALLOW_UNSIGNED_PROMOTE=true ci/scripts/promote-image.sh "$IMAGE_REF"
                            fi
                        '''
                    }
                }
            }
        }

        stage('Stage 4.5: Release Readiness Review & V&V Approval Gate') {
            when {
                beforeAgent true
                allOf {
                    expression { return env.CURRENT_BRANCH in ['main', 'master'] }
                    expression { params.DEPLOY_STRATEGY != 'SKIP' }
                }
            }
            steps {
                script {
                    // Parse and enforce safe boundary limits (minimum 1 minute, maximum 480 minutes)
                    def rawTimeout = params.PROMOTION_TIMEOUT_MINUTES ?: '60'
                    int timeoutMinutes = rawTimeout.isInteger() ? rawTimeout.toInteger() : 60
                    if (timeoutMinutes < 1) timeoutMinutes = 1
                    if (timeoutMinutes > 480) timeoutMinutes = 480

                    echo "=========================================================="
                    echo "RELEASE BASELINE READY FOR CONTROLLED DELIVERY"
                    echo "Jira Issue:         ${env.JIRA_ID}"
                    echo "Release Tag:        ${env.TARGET_RELEASE_TAG}"
                    echo "Image Digest:       ${env.REGISTRY_HOST}/${env.IMAGE_NAME}:${env.TARGET_RELEASE_TAG}"
                    echo "Target Hardware:    ${env.DEPLOY_SIL_AGENT_NAME} (${env.DEPLOY_HOST_IP})"
                    echo "Active Timeout:     ${timeoutMinutes} minute(s)"
                    echo "=========================================================="

                    // Notify Jira that the artifact is verified and awaiting deployment authorization
                    withCredentials([usernamePassword(credentialsId: 'jira-cloud-creds', usernameVariable: 'JIRA_USER', passwordVariable: 'JIRA_TOKEN')]) {
                        sh """
                            set -euo pipefail
                            CURL_CONF=\$(mktemp)
                            chmod 600 "\${CURL_CONF}"
                            trap 'rm -f "\${CURL_CONF}"' EXIT INT TERM
                            
                            AUTH_B64=\$(printf "%s:%s" "\${JIRA_USER}" "\${JIRA_TOKEN}" | base64 | tr -d '\\n')
                            echo "header = \\"Authorization: Basic \${AUTH_B64}\\"" > "\${CURL_CONF}"

                            curl -s -f -X POST \
                              -K "\${CURL_CONF}" \
                              -H "Accept: application/json" \
                              -H "Content-Type: application/json" \
                              -d '{"body": "📋 RELEASE READINESS GATE: Build [#${BUILD_NUMBER}|${env.BUILD_URL}] passed SonarQube SAST, unit tests, and Trivy CVE gating.\\n\\nArtifact [${env.TARGET_RELEASE_TAG}] is staged in Nexus and awaiting manual authorization to cutover to SIL Node [${env.DEPLOY_SIL_AGENT_NAME}]."}' \
                              "${env.JIRA_API_URL}/${env.JIRA_ID}/comment" || echo "[WARNING] Jira comment failed."
                        """
                    }

                    // Operator / V&V Approval Prompt with Automatic Timeout
                    timeout(time: timeoutMinutes, unit: 'MINUTES') {
                        input(
                            id: 'ProceedWithSILCutover',
                            message: "Authorize Blue/Green cutover for baseline ${env.TARGET_RELEASE_TAG} to SIL hardware (${env.DEPLOY_HOST_IP})?",
                            ok: 'Authorize & Deploy',
                            parameters: [
                                choice(
                                    name: 'AUTHORIZED_TARGET_SLOT',
                                    choices: ['AUTO', 'FORCE_BLUE', 'FORCE_GREEN'],
                                    description: 'Override slot destination or allow Ansible dynamic toggle'
                                ),
                                string(
                                    name: 'APPROVAL_JUSTIFICATION',
                                    defaultValue: 'V&V Scheduled Test Window',
                                    description: 'Reason for deployment authorization (recorded in Jira audit trail)'
                                )
                            ]
                        )
                    }
                }
            }
        }        

        stage('Stage 5: Deploy to SIL Hardware Node via Ansible') {
            when {
                beforeAgent true
                allOf {
                    expression { params.DEPLOY_STRATEGY == 'ANSIBLE' }
                    expression { return env.CURRENT_BRANCH in ['main', 'master'] }
                }
            }
            steps {
                withCredentials([
                    sshUserPrivateKey(credentialsId: 'sil-node-ssh-key', keyFileVariable: 'SSH_KEY_FILE'),
                    file(credentialsId: 'ansible-vault-password-file', variable: 'ANSIBLE_VAULT_PASSWORD_FILE'),
                    string(credentialsId: 'homelab-dns-flags', variable: 'HOMELAB_DNS_FLAGS')
                ]) {
                    withEnv(["HOST_WORKSPACE=${hostWorkspace}"]) {   // DooD: host path for docker -v
                        sh 'DOCKER_NET_FLAGS="$HOMELAB_DNS_FLAGS" ci/scripts/deploy-sil.sh ansible   # all logic shared by every CI tool'
                    }
                }
            }
        }

        stage('Stage 6: Deploy to SIL Hardware Node (Standalone SSH)') {
            when {
                beforeAgent true
                allOf {
                    expression { params.DEPLOY_STRATEGY == 'STANDALONE_SSH' }
                    expression { return env.CURRENT_BRANCH in ['main', 'master'] }
                }
            }
            steps {
                withCredentials([sshUserPrivateKey(credentialsId: 'sil-node-ssh-key', keyFileVariable: 'SSH_KEY_FILE')]) {
                    sh 'ci/scripts/deploy-sil.sh ssh   # all logic shared by every CI tool'
                }
            }
        }

        stage('Stage 7: Ingress Verification & Automated Recovery Ladder') {
            when {
                beforeAgent true
                allOf {
                    expression { params.DEPLOY_STRATEGY != 'SKIP' }
                    expression { params.ENABLE_INGRESS_HEALTH_CHECK == true }
                    expression { return env.CURRENT_BRANCH in ['main', 'master'] }
                }
            }
            steps {
                script {
                    withCredentials([
                        sshUserPrivateKey(credentialsId: 'sil-node-ssh-key', keyFileVariable: 'SSH_KEY_FILE'),
                        file(credentialsId: 'ansible-vault-password-file', variable: 'ANSIBLE_VAULT_PASSWORD_FILE'),
                        usernamePassword(credentialsId: 'jira-cloud-creds', usernameVariable: 'JIRA_USER', passwordVariable: 'JIRA_TOKEN')
                    ]) {
                        withEnv(["HOST_WORKSPACE=${hostWorkspace}", "HEALTH_URL=${env.HEALTH_CHECK_URL}", "JIRA_ISSUE=${env.JIRA_ID}"]) {
                            // 0 healthy, 2 rolled back (degraded), 1 double fault (node locked in 503)
                            int rc = sh(returnStatus: true, script: 'ci/scripts/verify-and-recover.sh   # all logic shared by every CI tool')
                            if (rc == 2) {
                                unstable('Rolled back: SIL node is running DEGRADED on the previous baseline.')
                            } else if (rc != 0) {
                                error('CRITICAL DOUBLE FAULT: both slots failed; SIL node locked in 503 fail-safe mode.')
                            }
                        }
                    }
                }
            }
            post {
                always {
                    archiveArtifacts allowEmptyArchive: true, artifacts: 'dast-reports/**'
                }
            }
        }
    }

    post {
        always {
            echo "--> Cleaning up pipeline workspace and dangling builder caches..."
            sh 'docker image prune -f || true'
            cleanWs deleteDirs: true, notFailBuild: true
        }
        success {
            script {
                echo "SUCCESS: Baseline ${BUILD_NUMBER} (${env.GIT_COMMIT_SHORT}) verified on branch [${env.CURRENT_BRANCH}]."
                
                if (env.CURRENT_BRANCH in ['main', 'master']) {
                    def dockerImageRef = "${env.REGISTRY_HOST}/${env.IMAGE_NAME}:${env.TARGET_RELEASE_TAG}"
                    def rawTarballUrl  = "${env.NEXUS_RAW_BASE}/sensor-gateway/jenkins-${BUILD_NUMBER}/mission-control-api-${env.TARGET_RELEASE_TAG}.tar.gz"
                    def rawShaUrl      = "${rawTarballUrl}.sha256"

                    def jiraCommentBody = """*CONFIGURATION AUDIT: BASELINE DEPLOYED TO SIL*
h4. Build & Delivery Telemetry
* *Jenkins Build Run:* [#${BUILD_NUMBER}|${env.BUILD_URL}]
* *Baseline Branch / Commit:* ${env.CURRENT_BRANCH} / ${env.GIT_COMMIT_SHORT}
* *Target SIL Node:* ${env.DEPLOY_SIL_AGENT_NAME} (${env.DEPLOY_HOST_IP} - Active Slot)

h4. Vetted Release Artifacts (Sonatype Nexus OSS)
* *Container Registry:* [${dockerImageRef}|http://${dockerImageRef}]
* *Raw Binary Archive:* [mission-control-api-${env.TARGET_RELEASE_TAG}.tar.gz|${rawTarballUrl}]
* *Integrity Digest:* [SHA-256 Verification Hash|${rawShaUrl}]

_Audit baseline recorded for Controlled Goods and V&V compliance._"""

                    withCredentials([usernamePassword(credentialsId: 'jira-cloud-creds', usernameVariable: 'JIRA_USER', passwordVariable: 'JIRA_TOKEN')]) {
                        def jsonPayload = groovy.json.JsonOutput.toJson([body: jiraCommentBody])
                        sh """
                            set -euo pipefail
                            CURL_CONF=\$(mktemp)
                            chmod 600 "\${CURL_CONF}"
                            trap 'rm -f "\${CURL_CONF}"' EXIT INT TERM
                            
                            AUTH_B64=\$(printf "%s:%s" "\${JIRA_USER}" "\${JIRA_TOKEN}" | base64 | tr -d '\\n')
                            echo "header = \\"Authorization: Basic \${AUTH_B64}\\"" > "\${CURL_CONF}"

                            curl -s -f -X POST \
                              -K "\${CURL_CONF}" \
                              -H "Accept: application/json" \
                              -H "Content-Type: application/json" \
                              -d '${jsonPayload}' \
                              "${env.JIRA_API_URL}/${env.JIRA_ID}/comment" || echo "[WARNING] Jira comment failed to post."
                        """
                    }
                }
            }
        }
        failure {
            script {
                echo "FAILURE: Pipeline execution halted on branch [${env.CURRENT_BRANCH}]."

                if (env.CURRENT_BRANCH in ['main', 'master'] && env.JIRA_ID) {
                    withCredentials([usernamePassword(credentialsId: 'jira-cloud-creds', usernameVariable: 'JIRA_USER', passwordVariable: 'JIRA_TOKEN')]) {
                        sh """
                            set -euo pipefail
                            CURL_CONF=\$(mktemp)
                            chmod 600 "\${CURL_CONF}"
                            trap 'rm -f "\${CURL_CONF}"' EXIT INT TERM
                            
                            AUTH_B64=\$(printf "%s:%s" "\${JIRA_USER}" "\${JIRA_TOKEN}" | base64 | tr -d '\\n')
                            echo "header = \\"Authorization: Basic \${AUTH_B64}\\"" > "\${CURL_CONF}"

                            curl -s -f -X POST \
                              -K "\${CURL_CONF}" \
                              -H "Accept: application/json" \
                              -H "Content-Type: application/json" \
                              -d '{"body": "BASELINE DEPLOYMENT HALTED: Build [#${BUILD_NUMBER}|${env.BUILD_URL}] (${env.GIT_COMMIT_SHORT}) on branch \\"${env.CURRENT_BRANCH}\\" failed execution.\\n\\nInspect Console Log: ${env.BUILD_URL}console"}' \
                              "${env.JIRA_API_URL}/${env.JIRA_ID}/comment" || echo "[WARNING] Jira failure comment failed to post."
                        """
                    }
                }
            }
        }
    }
}