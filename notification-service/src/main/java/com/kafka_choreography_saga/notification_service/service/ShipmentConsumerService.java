package com.kafka_choreography_saga.notification_service.service;

import org.springframework.kafka.annotation.KafkaListener;
import org.springframework.kafka.core.KafkaTemplate;
import org.springframework.stereotype.Service;

@Service
public class ShipmentConsumerService {

    private final KafkaTemplate<String,String> kafkaTemplate;

    ShipmentConsumerService(KafkaTemplate<String,String> kafkaTemplate) {
        this.kafkaTemplate = kafkaTemplate;
    }

    @KafkaListener(
            topics = "shipping-status",
            groupId = "inventory-group"
    )
    public void consume(String message) {
        System.out.println("Received: " + message);
//        kafkaTemplate.send("shipping-status","shipment done");
    }
}
