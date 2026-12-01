import { State } from './user.model';
import type { CountryCode } from 'libphonenumber-js/max';
export interface ClientVerification {
  status: 'pending' | 'verified_api' | 'not_applicable';
  source: string;
  observation: string;
  actor?: { id: number; name: string };
  timestamp?: string;
  audit?: ClientVerification[];
}
export type ClientOrigin = 'J2F' | 'COOLBOX';
export type LookupDocumentType = 'RUC' | 'DNI';
export interface DocumentLookup {
  business_name: string;
  address: string;
  status: string;
  condition: string;
  proof: string;
}
export interface Client {
  id: number;
  document_type: string;
  document_number: string;
  business_name: string;
  contact_name?: string;
  phone?: string;
  phone_country?: CountryCode | null;
  email?: string;
  address?: string;
  state_id: number;
  state?: State;
  origin?: ClientOrigin;
  verification?: ClientVerification;
}
export interface ClientImportResult {
  batch_id: number;
  total: number;
  created: number;
  updated: number;
  unchanged: number;
  rejected: number;
  rejections: {
    page: number;
    position: number;
    document_type: string | null;
    document_number: string | null;
    reason: string;
  }[];
}
export interface ClientApiCall {
  id: number;
  provider: 'COOLBOX' | 'Decolecta';
  operation: 'import_page' | 'RUC' | 'DNI';
  batch_id: number | null;
  page: number | null;
  attempt: number;
  started_at: string;
  duration_ms: number | null;
  http_status: number | null;
  outcome: 'running' | 'success' | 'failed';
}
export interface Vehicle {
  id: number;
  client_id: number;
  plate: string;
  brand?: string;
  model?: string;
  color?: string;
  vehicle_type?: string;
  state_id: number;
  state?: State;
  client?: Client;
  gps_devices?: GpsDevice[];
}
export interface GpsDevice {
  id: number;
  vehicle_id: number;
  imei: string;
  serial_number?: string;
  model?: string;
  provider?: string;
  sim_number?: string;
  state_id: number;
  state?: State;
  vehicle?: Vehicle;
}
export interface EventType {
  id: number;
  code: string;
  name: string;
  description?: string;
  default_priority: string;
  generates_alert: boolean;
  expected_action?: string;
  state_id: number;
  state?: State;
}
export type MasterKind = 'clients' | 'vehicles' | 'gps-devices' | 'event-types';

// Campos compartidos por los formularios de datos maestros.
export type MasterRecord = Partial<Client & Vehicle & GpsDevice & EventType> & {
  id: number;
  state_id: number;
};
export type MasterForm = Omit<Partial<MasterRecord>, 'client_id' | 'vehicle_id'> & {
  client_id?: number | null;
  vehicle_id?: number | null;
  document_proof?: string;
};
