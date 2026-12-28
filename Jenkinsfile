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
            defaultValue: 'https://nexus.homelab.local:8081/repository/raw-hosted',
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
        NEXUS_RAW_BASE                    = "${params.NEXUS_RAW_HOST_URL ?: 'https://nexus.homelab.local:8081/repository/raw-hosted'}"
        DOTNET_BUILDER_IMAGE              = 'nexus.homelab.local:8082/infrastructure/dotnet-builder:10.0-jdk21-sonar12.2.0-r7@sha256:714e46f6569a5e4985169d4fd379eaf8594939fe99244d1c774b63160ecf622a'
        SONAR_HOST_URL                    = "${params.SONAR_HOST_URL ?: 'http://nexus.homelab.local:9000'}"
        SONAR_PROJECT_KEY                 = 'mission-control-api'
        JIRA_API_URL                      = "${params.JIRA_ISSUE_API_ENDPOINT ?: 'https://cp4learning.atlassian.net/rest/api/2/issue'}"
        DEFECTDOJO_URL                    = 'http://defectdojo.homelab.local:8092'   // MCO-66; key = credential defectdojo-api-key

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

                    // Secret scan (gitleaks, full history, redacted) BEFORE the docs-only skip below:
                    // a secret in a README is still a secret. Known false positives are in
                    // ci/gitleaks-baseline.json; a new finding fails the build here.
                    // Needs a full clone: the script warns if the checkout is shallow.
                    withEnv(["HOST_WORKSPACE=${hostWorkspace}"]) {   // DooD: host path for docker -v
                        try {
                            sh 'ci/scripts/scan/secret-scan.sh'
                        } finally {
                            archiveArtifacts artifacts: 'secret-scan/*.json', allowEmptyArchive: true
                        }
                        // IaC scan (Trivy config on Dockerfiles), also before the docs-only skip.
                        try {
                            sh 'ci/scripts/scan/iac-scan.sh'
                        } finally {
                            archiveArtifacts artifacts: 'iac-scan/*', allowEmptyArchive: true
                        }
                        // Dependency vulnerability scan (Trivy fs on NuGet lock files).
                        try {
                            sh 'ci/scripts/scan/vuln-scan.sh'
                        } finally {
                            archiveArtifacts artifacts: 'vuln-scan/*', allowEmptyArchive: true
                        }
                        // Lint scan (hadolint on Dockerfiles, ShellCheck on scripts), MCO-59.
                        try {
                            sh 'ci/scripts/scan/lint-scan.sh'
                        } finally {
                            archiveArtifacts artifacts: 'lint-scan/*', allowEmptyArchive: true
                        }
                    }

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
                            // BUILDER_VERIFY=skip: like deploy, Jenkins has no cosign verify (DooD temp-dir
                            // mounts). The builder is still pinned by digest; the other three tools verify it.
                            sh 'BUILDER_VERIFY=skip DOCKER_NET_FLAGS="$HOMELAB_DNS_FLAGS" ci/scripts/build/build-and-test.sh   # all logic shared by every CI tool'
                        }
                    }
                }
            }
            post {
                always {
                    junit allowEmptyResults: true, testResults: 'TestResults/junit.xml'
                    archiveArtifacts allowEmptyArchive: true, artifacts: 'TestResults/*.trx'
                    archiveArtifacts allowEmptyArchive: true, artifacts: 'native-scan/*'
                    archiveArtifacts allowEmptyArchive: true, artifacts: 'licence-scan/*'
                }
                // RESULT_* feed ci/scripts/traceability/release-report.sh (Jira text from what really ran)
                success { script { env.RESULT_BUILD_TEST = 'success' } }
                failure { script { env.RESULT_BUILD_TEST = 'failure' } }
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
                    // DooD: the raw-release SBOM runs Trivy in docker, which needs the host path (MCO-55)
                    withEnv(["HOST_WORKSPACE=${hostWorkspace}"]) {
                        sh 'CI_TOOL=jenkins ci/scripts/release/publish-raw.sh   # all logic shared by every CI tool'
                    }
                }
                script { env.RAW_ARTIFACT_URL = sh(returnStdout: true, script: 'sed -n "s/^RAW_ARTIFACT_URL=//p" raw.env 2>/dev/null || true').trim() }
            }
            post {
                success { script { env.RESULT_RAW = 'success' } }
                failure { script { env.RESULT_RAW = 'failure' } }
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
                        sh 'ci/scripts/build/container-build-publish.sh   # all logic shared by every CI tool'
                        // No Jenkins signer yet: promote after the scan only, flagged in the log.
                        sh '''
                            set -euo pipefail
                            if [ "$PUBLISH" = "true" ]; then
                              . ./image.env
                              ALLOW_UNSIGNED_PROMOTE=true ci/scripts/release/promote-image.sh "$IMAGE_REF"
                            fi
                        '''
                    }
                }
                script { env.IMAGE_REF = sh(returnStdout: true, script: 'sed -n "s/^IMAGE_REF=//p" image.env 2>/dev/null || true').trim() }
            }
            post {
                // MCO-64: candidate-* and digest-<platform>.json/.txt/.html/.sarif + -gate.txt
                always { archiveArtifacts allowEmptyArchive: true, artifacts: 'image-scan/*' }
                // No Jenkins signer: RESULT_SIGN stays unset, so the Jira comment says NOT RUN.
                success { script { env.RESULT_IMAGE = 'success' } }
                failure { script { env.RESULT_IMAGE = 'failure' } }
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

                    // Jira comment from the real gate results (Jenkins neither signs nor verifies: says NOT RUN)
                    withCredentials([usernamePassword(credentialsId: 'jira-cloud-creds', usernameVariable: 'JIRA_USER', passwordVariable: 'JIRA_TOKEN')]) {
                        withEnv(releaseReportEnv()) {
                            sh 'ci/scripts/traceability/release-report.sh rrr   # all logic shared by every CI tool'
                        }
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
                        sh 'DOCKER_NET_FLAGS="$HOMELAB_DNS_FLAGS" ci/scripts/deploy/deploy-sil.sh ansible   # all logic shared by every CI tool'
                    }
                }
            }
            post {
                success { script { env.RESULT_DEPLOY = 'success' } }
                failure { script { env.RESULT_DEPLOY = 'failure' } }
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
                    sh 'ci/scripts/deploy/deploy-sil.sh ssh   # all logic shared by every CI tool'
                }
            }
            post {
                success { script { env.RESULT_DEPLOY = 'success' } }
                failure { script { env.RESULT_DEPLOY = 'failure' } }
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
                            // 0 healthy, 2 rolled back (degraded), 3 DAST failed (deploy healthy), 1 double fault (node locked in 503)
                            int rc = sh(returnStatus: true, script: 'ci/scripts/deploy/verify-and-recover.sh   # all logic shared by every CI tool')
                            env.RESULT_HEALTH = (rc == 0) ? 'success' : ((rc == 2) ? 'degraded' : 'failure')
                            if (rc == 2) {
                                unstable('Rolled back: SIL node is running DEGRADED on the previous baseline.')
                            } else if (rc == 3) {
                                error('DAST failed: ZAP reached no endpoint, did not run, or ZAP_POLICY=enforce found alerts. The deploy itself is healthy.')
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
            script {
                // Audit summary from what really ran; must run before cleanWs removes ci/scripts.
                if (env.CURRENT_BRANCH in ['main', 'master']) {
                    withCredentials([usernamePassword(credentialsId: 'jira-cloud-creds', usernameVariable: 'JIRA_USER', passwordVariable: 'JIRA_TOKEN')]) {
                        withEnv(releaseReportEnv()) {
                            sh 'ci/scripts/traceability/release-report.sh summary || true   # all logic shared by every CI tool'
                        }
                    }
                    // MCO-65: reports + evidence.json + raw release SBOM/provenance in one zip, uploaded to
                    // Nexus next to the raw release. UNSIGNED: Jenkins has no Vault signer (MANIFEST.txt says so).
                    // returnStatus: a failure marks the build unstable but still lets cleanWs run.
                    withCredentials([usernamePassword(credentialsId: 'nexus-docker-creds', usernameVariable: 'NEXUS_USER', passwordVariable: 'NEXUS_PASS')]) {
                        withEnv(releaseReportEnv()) {
                            int rc = sh(returnStatus: true, script: 'ci/scripts/traceability/evidence-bundle.sh')
                            if (rc != 0) { unstable('Evidence bundle not built or not uploaded to Nexus (MCO-65).') }
                        }
                    }
                    archiveArtifacts allowEmptyArchive: true, artifacts: 'release-report/**'
                    // MCO-66: the same reports to DefectDojo. Non-blocking: a failed push marks the build
                    // unstable, a missing credential skips it (the push is optional until the homelab has it).
                    try {
                        withCredentials([string(credentialsId: 'defectdojo-api-key', variable: 'DEFECTDOJO_API_KEY')]) {
                            withEnv(releaseReportEnv()) {
                                // SonarQube's open issues + hotspots from its API, if the optional credential exists.
                                try {
                                    withCredentials([string(credentialsId: 'sonar-read-token', variable: 'SONAR_READ_TOKEN')]) {
                                        sh 'ci/scripts/traceability/sonar-export.sh || echo "WARNING: SonarQube export failed; pushing the other reports"'
                                    }
                                } catch (org.jenkinsci.plugins.credentialsbinding.impl.CredentialNotFoundException e) {
                                    echo "No Jenkins credential 'sonar-read-token': SonarQube not exported."
                                }
                                int rc = sh(returnStatus: true, script: 'ci/scripts/traceability/defectdojo-push.sh')
                                if (rc != 0) { unstable('DefectDojo push failed (MCO-66); see defectdojo/defectdojo-push.txt.') }
                            }
                        }
                        archiveArtifacts allowEmptyArchive: true, artifacts: 'defectdojo/**'
                    } catch (org.jenkinsci.plugins.credentialsbinding.impl.CredentialNotFoundException e) {
                        echo "No Jenkins credential 'defectdojo-api-key': DefectDojo push skipped."
                    }
                }
            }
            echo "--> Cleaning up pipeline workspace and dangling builder caches..."
            sh 'docker image prune -f || true'
            cleanWs deleteDirs: true, notFailBuild: true
        }
        success {
            echo "SUCCESS: Baseline ${BUILD_NUMBER} (${env.GIT_COMMIT_SHORT}) verified on branch [${env.CURRENT_BRANCH}]."
        }
        failure {
            echo "FAILURE: Pipeline execution halted on branch [${env.CURRENT_BRANCH}]."
        }
    }
}

// Env for ci/scripts/traceability/release-report.sh. Jenkins has no signer and no verify-before-deploy, so
// RESULT_SIGN and RESULT_VERIFY are left unset and reported as NOT RUN (honest, not hidden).
def releaseReportEnv() {
    return [
        'CI_TOOL=Jenkins',
        "RUN_ID=${env.BUILD_NUMBER}",
        "RUN_URL=${env.BUILD_URL}",
        "BRANCH=${env.CURRENT_BRANCH}",
        "SHORT_SHA=${env.GIT_COMMIT_SHORT}",
        "JIRA_ISSUE=${env.JIRA_ID ?: ''}",
        "TRIVY_SCAN=${params.ENABLE_TRIVY_SCAN}",
        "RESULT_BUILD_TEST=${env.RESULT_BUILD_TEST ?: ''}",
        "RESULT_RAW=${env.RESULT_RAW ?: ''}",
        "RESULT_IMAGE=${env.RESULT_IMAGE ?: ''}",
        "RESULT_DEPLOY=${env.RESULT_DEPLOY ?: ''}",
        "RESULT_HEALTH=${env.RESULT_HEALTH ?: ''}",
        "IMAGE_REF=${env.IMAGE_REF ?: ''}",
        "RAW_ARTIFACT_URL=${env.RAW_ARTIFACT_URL ?: ''}",
        "GIT_COMMIT_FULL=${env.GIT_COMMIT ?: ''}"
    ]
}
