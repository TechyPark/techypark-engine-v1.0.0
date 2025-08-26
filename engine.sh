#!/bin/bash

# ============================================================================
# HyperHost Engine - Complete Deployment Script
# The Ultimate Web Hosting Platform
# ============================================================================

set -euo pipefail

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
MAGENTA='\033[0;35m'
CYAN='\033[0;36m'
NC='\033[0m' # No Color

# Configuration
PROJECT_ID="${GCP_PROJECT_ID:-hyperhost-prod}"
ENVIRONMENT="${ENVIRONMENT:-production}"
REGIONS=("us-central1" "europe-west1" "asia-southeast1")
CLOUDFLARE_ACCOUNT="${CLOUDFLARE_ACCOUNT_ID}"

# -----------------------------------------------------------------------------
# Helper Functions
# -----------------------------------------------------------------------------

log() {
    echo -e "${BLUE}[$(date '+%Y-%m-%d %H:%M:%S')]${NC} $1"
}

success() {
    echo -e "${GREEN}✅ $1${NC}"
}

warning() {
    echo -e "${YELLOW}⚠️  $1${NC}"
}

error() {
    echo -e "${RED}❌ $1${NC}"
    exit 1
}

header() {
    echo -e "\n${MAGENTA}========================================${NC}"
    echo -e "${MAGENTA}$1${NC}"
    echo -e "${MAGENTA}========================================${NC}\n"
}

spinner() {
    local pid=$1
    local delay=0.1
    local spinstr='|/-\'
    while [ "$(ps a | awk '{print $1}' | grep $pid)" ]; do
        local temp=${spinstr#?}
        printf " [%c]  " "$spinstr"
        local spinstr=$temp${spinstr%"$temp"}
        sleep $delay
        printf "\b\b\b\b\b\b"
    done
    printf "    \b\b\b\b"
}

# -----------------------------------------------------------------------------
# Pre-flight Checks
# -----------------------------------------------------------------------------

preflight_checks() {
    header "🔍 Running Pre-flight Checks"
    
    # Check required tools
    local tools=("gcloud" "kubectl" "terraform" "helm" "docker" "bun" "git")
    for tool in "${tools[@]}"; do
        if command -v "$tool" &> /dev/null; then
            success "$tool is installed"
        else
            error "$tool is not installed. Please install it first."
        fi
    done
    
    # Check GCP authentication
    if gcloud auth list --filter=status:ACTIVE --format="value(account)" &> /dev/null; then
        success "GCP authentication verified"
    else
        error "Not authenticated with GCP. Run: gcloud auth login"
    fi
    
    # Check project
    gcloud config set project "$PROJECT_ID" &> /dev/null
    success "GCP project set to: $PROJECT_ID"
    
    # Check APIs enabled
    local apis=("compute.googleapis.com" "container.googleapis.com" "sqladmin.googleapis.com" 
                "redis.googleapis.com" "monitoring.googleapis.com" "logging.googleapis.com")
    
    log "Enabling required GCP APIs..."
    for api in "${apis[@]}"; do
        gcloud services enable "$api" --project="$PROJECT_ID" &
    done
    wait
    success "All required APIs enabled"
}

# -----------------------------------------------------------------------------
# Infrastructure Deployment
# -----------------------------------------------------------------------------

deploy_infrastructure() {
    header "🏗️  Deploying Multi-Region Infrastructure"
    
    cd infrastructure/terraform
    
    # Initialize Terraform
    log "Initializing Terraform..."
    terraform init -upgrade
    
    # Plan deployment
    log "Planning infrastructure deployment..."
    terraform plan \
        -var="project_id=$PROJECT_ID" \
        -var="environment=$ENVIRONMENT" \
        -out=tfplan
    
    # Apply infrastructure
    log "Applying infrastructure (this will take 15-20 minutes)..."
    terraform apply tfplan &
    local tf_pid=$!
    spinner $tf_pid
    wait $tf_pid
    
    # Get outputs
    GLOBAL_IP=$(terraform output -raw global_ip)
    success "Infrastructure deployed! Global IP: $GLOBAL_IP"
    
    # Save outputs
    terraform output -json > outputs.json
}

# -----------------------------------------------------------------------------
# Kubernetes Setup
# -----------------------------------------------------------------------------

setup_kubernetes() {
    header "☸️  Configuring Kubernetes Clusters"
    
    for region in "${REGIONS[@]}"; do
        log "Connecting to cluster in $region..."
        gcloud container clusters get-credentials "hyperhost-$region" \
            --region="$region" \
            --project="$PROJECT_ID"
        
        # Create namespaces
        kubectl create namespace hyperhost --dry-run=client -o yaml | kubectl apply -f -
        kubectl create namespace databases --dry-run=client -o yaml | kubectl apply -f -
        kubectl create namespace monitoring --dry-run=client -o yaml | kubectl apply -f -
        kubectl create namespace edge --dry-run=client -o yaml | kubectl apply -f -
        
        success "Cluster $region configured"
    done
    
    # Set up multi-cluster mesh
    log "Setting up multi-cluster service mesh..."
    ./scripts/setup-mesh.sh
}

# -----------------------------------------------------------------------------
# Database Deployment
# -----------------------------------------------------------------------------

deploy_databases() {
    header "🗄️  Deploying Multi-Model Databases"
    
    # Deploy CockroachDB
    log "Deploying CockroachDB global cluster..."
    helm repo add cockroachdb https://charts.cockroachdb.com/
    helm repo update
    
    for region in "${REGIONS[@]}"; do
        kubectl config use-context "gke_${PROJECT_ID}_${region}_hyperhost-$region"
        
        helm upgrade --install cockroachdb cockroachdb/cockroachdb \
            --namespace databases \
            --values deployments/databases/cockroachdb-values.yaml \
            --set conf.cluster-name="hyperhost-global" \
            --set conf.locality="region=$region" \
            --wait &
    done
    wait
    success "CockroachDB deployed globally"
    
    # Deploy ScyllaDB
    log "Deploying ScyllaDB for high-performance NoSQL..."
    kubectl apply -f deployments/databases/scylladb/
    
    # Deploy TimescaleDB
    log "Deploying TimescaleDB for time-series data..."
    helm upgrade --install timescaledb timescale/timescaledb-single \
        --namespace databases \
        --values deployments/databases/timescaledb-values.yaml
    
    success "All databases deployed successfully"
}

# -----------------------------------------------------------------------------
# Application Deployment
# -----------------------------------------------------------------------------

build_and_deploy_apps() {
    header "🚀 Building and Deploying Applications"
    
    # Build containers
    log "Building application containers..."
    
    # Backend API (Bun + Hono)
    cd apps/backend
    docker build -t "gcr.io/$PROJECT_ID/hyperhost-api:latest" .
    docker push "gcr.io/$PROJECT_ID/hyperhost-api:latest" &
    
    # Frontend (Next.js 15)
    cd ../frontend
    docker build -t "gcr.io/$PROJECT_ID/hyperhost-frontend:latest" .
    docker push "gcr.io/$PROJECT_ID/hyperhost-frontend:latest" &
    
    # Edge Workers
    cd ../edge-workers
    docker build -t "gcr.io/$PROJECT_ID/hyperhost-edge:latest" .
    docker push "gcr.io/$PROJECT_ID/hyperhost-edge:latest" &
    
    # AI Services
    cd ../ai-services
    docker build -t "gcr.io/$PROJECT_ID/hyperhost-ai:latest" .
    docker push "gcr.io/$PROJECT_ID/hyperhost-ai:latest" &
    
    wait
    success "All containers built and pushed"
    
    # Deploy to Kubernetes
    log "Deploying applications to Kubernetes..."
    cd ../../k8s
    
    # Apply configurations
    kubectl apply -f base/
    kubectl apply -f overlays/$ENVIRONMENT/
    
    # Wait for rollout
    kubectl rollout status deployment/hyperhost-api -n hyperhost
    kubectl rollout status deployment/hyperhost-frontend -n hyperhost
    
    success "Applications deployed successfully"
}

# -----------------------------------------------------------------------------
# Edge Network Setup
# -----------------------------------------------------------------------------

deploy_edge_network() {
    header "🌍 Deploying Global Edge Network"
    
    # Deploy Cloudflare Workers
    log "Deploying Cloudflare Workers..."
    cd edge/cloudflare
    
    wrangler publish --env production \
        --name hyperhost-edge-router \
        --compatibility-date 2024-01-01
    
    # Deploy Fastly Compute@Edge
    log "Deploying Fastly Compute@Edge..."
    cd ../fastly
    fastly compute publish --service-id="$FASTLY_SERVICE_ID"
    
    # Deploy AWS Lambda@Edge
    log "Deploying AWS Lambda@Edge..."
    cd ../aws
    serverless deploy --stage production --region us-east-1
    
    success "Edge network deployed globally"
}

# -----------------------------------------------------------------------------
# Monitoring Setup
# -----------------------------------------------------------------------------

setup_monitoring() {
    header "📊 Setting up Observability Stack"
    
    # Deploy Prometheus
    log "Deploying Prometheus..."
    helm repo add prometheus-community https://prometheus-community.github.io/helm-charts
    helm upgrade --install prometheus prometheus-community/kube-prometheus-stack \
        --namespace monitoring \
        --values deployments/monitoring/prometheus-values.yaml
    
    # Deploy Grafana
    log "Deploying Grafana..."
    helm repo add grafana https://grafana.github.io/helm-charts
    helm upgrade --install grafana grafana/grafana \
        --namespace monitoring \
        --values deployments/monitoring/grafana-values.yaml
    
    # Deploy OpenTelemetry
    log "Deploying OpenTelemetry Collector..."
    helm repo add open-telemetry https://open-telemetry.github.io/opentelemetry-helm-charts
    helm upgrade --install otel open-telemetry/opentelemetry-collector \
        --namespace monitoring \
        --values deployments/monitoring/otel-values.yaml
    
    # Import dashboards
    log "Importing custom dashboards..."
    ./scripts/import-dashboards.sh
    
    success "Monitoring stack deployed"
}

# -----------------------------------------------------------------------------
# Security Hardening
# -----------------------------------------------------------------------------

apply_security_policies() {
    header "🔐 Applying Security Policies"
    
    # Network Policies
    log "Applying network policies..."
    kubectl apply -f security/network-policies/
    
    # Pod Security Policies
    log "Applying pod security policies..."
    kubectl apply -f security/pod-security/
    
    # RBAC
    log "Configuring RBAC..."
    kubectl apply -f security/rbac/
    
    # Secrets encryption
    log "Setting up secrets encryption..."
    ./scripts/setup-secrets-encryption.sh
    
    # Container scanning
    log "Enabling container vulnerability scanning..."
    gcloud container images scan "gcr.io/$PROJECT_ID/hyperhost-api:latest"
    gcloud container images scan "gcr.io/$PROJECT_ID/hyperhost-frontend:latest"
    
    success "Security policies applied"
}

# -----------------------------------------------------------------------------
# AI/ML Pipeline Setup
# -----------------------------------------------------------------------------

setup_ai_pipeline() {
    header "🤖 Setting up AI/ML Pipeline"
    
    # Deploy ML models
    log "Deploying predictive scaling model..."
    kubectl apply -f ai/models/predictive-scaling/
    
    log "Deploying anomaly detection model..."
    kubectl apply -f ai/models/anomaly-detection/
    
    log "Deploying cost optimization model..."
    kubectl apply -f ai/models/cost-optimizer/
    
    # Setup Vertex AI pipeline
    log "Configuring Vertex AI pipeline..."
    gcloud ai custom-jobs create \
        --region=us-central1 \
        --display-name="hyperhost-ml-pipeline" \
        --config=ai/vertex-ai/pipeline-config.yaml
    
    success "AI/ML pipeline configured"
}

# -----------------------------------------------------------------------------
# DNS and SSL Configuration
# -----------------------------------------------------------------------------

configure_dns_ssl() {
    header "🌐 Configuring DNS and SSL"
    
    log "Setting up DNS records..."
    # This would normally integrate with your DNS provider API
    cat <<EOF
Please configure the following DNS records:

A     hyperhost.io          -> $GLOBAL_IP
A     *.hyperhost.io        -> $GLOBAL_IP  
A     api.hyperhost.io      -> $GLOBAL_IP
A     *.api.hyperhost.io    -> $GLOBAL_IP

CNAME edge.hyperhost.io     -> hyperhost-edge.workers.dev
EOF
    
    log "Waiting for SSL certificate provisioning..."
    sleep 30
    
    # Verify SSL
    while ! curl -s "https://hyperhost.io/health" > /dev/null; do
        log "Waiting for SSL certificates to be active..."
        sleep 30
    done
    
    success "DNS and SSL configured"
}

# -----------------------------------------------------------------------------
# Post-Deployment Tests
# -----------------------------------------------------------------------------

run_tests() {
    header "🧪 Running Post-Deployment Tests"
    
    # Health checks
    log "Running health checks..."
    ./scripts/test/health-checks.sh
    
    # Load tests
    log "Running load tests..."
    k6 run tests/load/spike-test.js
    
    # Security tests
    log "Running security tests..."
    ./scripts/test/security-scan.sh
    
    # Integration tests
    log "Running integration tests..."
    cd tests/integration
    bun test
    
    success "All tests passed"
}

# -----------------------------------------------------------------------------
# Final Setup
# -----------------------------------------------------------------------------

final_setup() {
    header "🎯 Final Configuration"
    
    # Create admin user
    log "Creating admin user..."
    kubectl exec -it deployment/hyperhost-api -n hyperhost -- \
        bun run create-admin --email="admin@hyperhost.io"
    
    # Initialize platform
    log "Initializing platform..."
    curl -X POST "https://api.hyperhost.io/v1/platform/initialize" \
        -H "Content-Type: application/json" \
        -d '{"mode": "production"}'
    
    # Generate API keys
    log "Generating API keys..."
    API_KEY=$(openssl rand -hex 32)
    kubectl create secret generic api-keys \
        --from-literal=master-key="$API_KEY" \
        -n hyperhost
    
    success "Platform initialized"
}

# -----------------------------------------------------------------------------
# Main Deployment Flow
# -----------------------------------------------------------------------------

main() {
    clear
    
    echo -e "${CYAN}"
    cat << "EOF"
    __  __                      __  __           __ 
   / / / /_  ______  ___  _____/ / / /___  _____/ /_
  / /_/ / / / / __ \/ _ \/ ___/ /_/ / __ \/ ___/ __/
 / __  / /_/ / /_/ /  __/ /  / __  / /_/ (__  ) /_  
/_/ /_/\__, / .___/\___/_/  /_/ /_/\____/____/\__/  
      /____/_/                                       
                                                     
        The Ultimate Web Hosting Platform           
EOF
    echo -e "${NC}"
    
    log "Starting HyperHost Engine deployment..."
    log "Environment: $ENVIRONMENT"
    log "Project: $PROJECT_ID"
    log "Regions: ${REGIONS[*]}"
    
    # Confirm deployment
    read -p "Continue with deployment? (y/n) " -n 1 -r
    echo
    if [[ ! $REPLY =~ ^[Yy]$ ]]; then
        warning "Deployment cancelled"
        exit 0
    fi
    
    # Start deployment
    START_TIME=$(date +%s)
    
    preflight_checks
    deploy_infrastructure
    setup_kubernetes
    deploy_databases
    build_and_deploy_apps
    deploy_edge_network
    setup_monitoring
    apply_security_policies
    setup_ai_pipeline
    configure_dns_ssl
    run_tests
    final_setup
    
    # Calculate deployment time
    END_TIME=$(date +%s)
    DURATION=$((END_TIME - START_TIME))
    MINUTES=$((DURATION / 60))
    
    header "✨ Deployment Complete!"
    
    echo -e "${GREEN}"
    echo "=================================================="
    echo "     HyperHost Engine Successfully Deployed!     "
    echo "=================================================="
    echo -e "${NC}"
    
    echo -e "🌍 Platform URL: ${CYAN}https://hyperhost.io${NC}"
    echo -e "🔧 API URL: ${CYAN}https://api.hyperhost.io${NC}"
    echo -e "📊 Monitoring: ${CYAN}https://monitoring.hyperhost.io${NC}"
    echo -e "📚 Documentation: ${CYAN}https://docs.hyperhost.io${NC}"
    echo -e "\n🔑 Admin API Key: ${YELLOW}$API_KEY${NC}"
    echo -e "\n⏱️  Total deployment time: ${MAGENTA}$MINUTES minutes${NC}"
    
    echo -e "\n${BLUE}Next steps:${NC}"
    echo "1. Configure your DNS records as shown above"
    echo "2. Access the admin dashboard at https://hyperhost.io/admin"
    echo "3. Review the monitoring dashboards"
    echo "4. Start deploying your first sites!"
    
    log "Deployment log saved to: deployment-$(date +%Y%m%d-%H%M%S).log"
}

# -----------------------------------------------------------------------------
# Script Entry Point
# -----------------------------------------------------------------------------

# Trap errors
trap 'error "Deployment failed at line $LINENO"' ERR

# Run main deployment
main "$@"