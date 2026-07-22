terraform {
  required_providers {
    google = {
      source  = "hashicorp/google"
      version = "~> 5.0"
    }
  }
}

provider "google" {
  project = var.project_id
  region  = var.region
}

############################
# VARIABLES
############################

variable "project_id" {
  description = "GCP Project ID jaha resources create honge"
  type        = string
}

variable "region" {
  default = "asia-south1"
}

variable "zone1" {
  default = "asia-south1-a"
}

variable "zone2" {
  default = "asia-south1-b"
}

variable "cluster_version" {
  description = "GKE master version"
  default     = "1.31"
}

############################
# VPC
############################

resource "google_compute_network" "gke_vpc" {
  name                    = "gke-vpc"
  auto_create_subnetworks = false
}

############################
# SUBNETS
# GCP me public/private ka concept route-based hota hai,
# isliye names same rakhe hain taaki structure match kare
############################

resource "google_compute_subnetwork" "public1" {
  name          = "public-subnet-1"
  ip_cidr_range = "10.0.1.0/24"
  region        = var.region
  network       = google_compute_network.gke_vpc.id
}

resource "google_compute_subnetwork" "public2" {
  name          = "public-subnet-2"
  ip_cidr_range = "10.0.2.0/24"
  region        = var.region
  network       = google_compute_network.gke_vpc.id
}

resource "google_compute_subnetwork" "private1" {
  name                     = "private-subnet-1"
  ip_cidr_range            = "10.0.3.0/24"
  region                   = var.region
  network                  = google_compute_network.gke_vpc.id
  private_ip_google_access = true

  secondary_ip_range {
    range_name    = "pods-range-1"
    ip_cidr_range = "10.10.0.0/16"
  }
  secondary_ip_range {
    range_name    = "services-range-1"
    ip_cidr_range = "10.20.0.0/20"
  }
}

resource "google_compute_subnetwork" "private2" {
  name                     = "private-subnet-2"
  ip_cidr_range            = "10.0.4.0/24"
  region                   = var.region
  network                  = google_compute_network.gke_vpc.id
  private_ip_google_access = true

  secondary_ip_range {
    range_name    = "pods-range-2"
    ip_cidr_range = "10.30.0.0/16"
  }
  secondary_ip_range {
    range_name    = "services-range-2"
    ip_cidr_range = "10.40.0.0/20"
  }
}

############################
# CLOUD ROUTER + NAT
# (NAT Gateway ka GCP equivalent)
############################

resource "google_compute_router" "router" {
  name    = "gke-router"
  network = google_compute_network.gke_vpc.id
  region  = var.region
}

resource "google_compute_router_nat" "nat" {
  name                               = "gke-nat"
  router                             = google_compute_router.router.name
  region                             = var.region
  nat_ip_allocate_option             = "AUTO_ONLY"
  source_subnetwork_ip_ranges_to_nat = "LIST_OF_SUBNETWORKS"

  subnetwork {
    name                    = google_compute_subnetwork.private1.id
    source_ip_ranges_to_nat = ["ALL_IP_RANGES"]
  }
  subnetwork {
    name                    = google_compute_subnetwork.private2.id
    source_ip_ranges_to_nat = ["ALL_IP_RANGES"]
  }
}

############################
# FIREWALL RULES
# (Security Group ka equivalent)
############################

resource "google_compute_firewall" "allow_all_ingress" {
  name          = "allow-all-ingress-fw"
  network       = google_compute_network.gke_vpc.id
  direction     = "INGRESS"
  source_ranges = ["0.0.0.0/0"]

  allow {
    protocol = "all"
  }
}

resource "google_compute_firewall" "allow_all_egress" {
  name               = "allow-all-egress-fw"
  network            = google_compute_network.gke_vpc.id
  direction          = "EGRESS"
  destination_ranges = ["0.0.0.0/0"]

  allow {
    protocol = "all"
  }
}

############################
# SERVICE ACCOUNT - GKE NODES
# (Worker IAM role ka equivalent, cluster ke liye alag
# role ki zaroorat nahi hoti kyuki GKE control plane
# fully Google managed hota hai)
############################

resource "google_service_account" "gke_node_sa" {
  account_id   = "gke-worker-sa"
  display_name = "GKE Worker Node Service Account"
}

resource "google_project_iam_member" "node_sa_roles" {
  for_each = toset([
    "roles/logging.logWriter",
    "roles/monitoring.metricWriter",
    "roles/monitoring.viewer",
    "roles/artifactregistry.reader",
    "roles/storage.objectViewer",
  ])

  project = var.project_id
  role    = each.value
  member  = "serviceAccount:${google_service_account.gke_node_sa.email}"
}

############################
# GKE CLUSTER
# (EKS cluster ka equivalent)
############################

resource "google_container_cluster" "gke" {
  name     = "amit"
  location = var.region

  network    = google_compute_network.gke_vpc.id
  subnetwork = google_compute_subnetwork.private1.id

  min_master_version = var.cluster_version

  remove_default_node_pool = true
  initial_node_count       = 1

  ip_allocation_policy {
    cluster_secondary_range_name  = "pods-range-1"
    services_secondary_range_name = "services-range-1"
  }

  private_cluster_config {
    enable_private_nodes    = true
    enable_private_endpoint = false
    master_ipv4_cidr_block  = "172.16.0.0/28"
  }

  workload_identity_config {
    workload_pool = "${var.project_id}.svc.id.goog"
  }

  # coredns, kube-proxy, VPC-native networking (CNI) ye sab
  # GKE me built-in aur Google-managed hote hain, isliye
  # inke liye alag se addon resource ki zaroorat nahi
  addons_config {
    horizontal_pod_autoscaling {
      disabled = false
    }

    gce_persistent_disk_csi_driver_config {
      enabled = true
    }
  }
}

############################
# NODE GROUP
# (EKS Node Group ka equivalent)
############################

resource "google_container_node_pool" "node_group" {
  name     = "gke-node-group"
  cluster  = google_container_cluster.gke.name
  location = var.region

  node_count = 4

  autoscaling {
    min_node_count = 1
    max_node_count = 6
  }

  node_config {
    machine_type    = "e2-medium"
    service_account = google_service_account.gke_node_sa.email

    oauth_scopes = [
      "https://www.googleapis.com/auth/cloud-platform"
    ]

    labels = {
      environment = "dev"
      project     = "gke-project"
      owner       = "veeraops"
    }
  }
}

############################
# BASTION / MANAGEMENT VM
# (aws_instance "eks" ka equivalent)
############################

resource "google_compute_instance" "bastion" {
  name         = "gke-bastion"
  machine_type = "e2-medium"
  zone         = var.zone1

  boot_disk {
    initialize_params {
      image = "debian-cloud/debian-12"
      size  = 30
    }
  }

  network_interface {
    subnetwork = google_compute_subnetwork.public1.id
    access_config {} # public IP assign karega
  }

  service_account {
    email  = google_service_account.gke_node_sa.email
    scopes = ["https://www.googleapis.com/auth/cloud-platform"]
  }

  metadata_startup_script = <<-EOF
    #!/bin/bash
    apt-get update -y

    # ----------------------------- Install kubectl -----------------------------
    curl -LO "https://dl.k8s.io/release/$(curl -L -s https://dl.k8s.io/release/stable.txt)/bin/linux/amd64/kubectl"
    chmod +x kubectl
    mv kubectl /usr/local/bin/kubectl

    kubectl version --client || true

    # ----------------------------- Install gcloud + gke-auth-plugin -------------------------------
    curl -sSL https://sdk.cloud.google.com | bash
    exec -l $SHELL
    gcloud components install gke-gcloud-auth-plugin --quiet || true
  EOF
}
